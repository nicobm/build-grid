# recomp-farm

Granja de compilación y pruebas **100% LAN** para el taller de recompilación de
juegos. Un `master.sh` manda comandos a N `slave.sh` y devuelve los logs.

- **Todo corre en podman rootless.** No se usa toolbox en ningún momento.
- Los contenedores **no ven el filesystem del host** (ni `$HOME` ni el proyecto):
  sólo un volumen propio (`slave-workspace` / `master-workspace`).
- Los slaves **no tienen internet**: nftables dentro del contenedor sólo deja
  salir a rangos RFC1918 (la LAN).
- No usa SSH. El master **sale** a buscar a los slaves y les habla por TCP
  (puerto 47824); los slaves sólo escuchan.
- No hay lista fija de máquinas: el master escanea la LAN y las que estén
  corriendo `slave.sh` aparecen solas (y quedan cacheadas).
- El límite de CPU lo elegís vos al lanzar el script.

> El proyecto se renombró de **podman-distcc** a **recomp-farm**. El script, el
> contenedor y los volúmenes usan `recomp-farm`; la imagen es
> `localhost/recomp-farm:arch`.

---

## 0. Script unificado (recomendado)

`recomp-farm.sh` reemplaza a `master.sh` + `slave.sh` con un solo comando y un
contenedor persistente por máquina.

```bash
# en cada máquina de la LAN (worker)
bash recomp-farm.sh 60

# en la VM (master, detectado por la red 10.0.2.0/24)
bash recomp-farm.sh 60

# desde la VM
bash recomp-farm.sh status
bash recomp-farm.sh build -- make -j{total_slots}
bash recomp-farm.sh run -- 'uname -a'
bash recomp-farm.sh down
```

El rol se autodetecta: la VM con NAT (10.0.2.0/24, gateway 10.0.2.2) es el
master y escanea la LAN; el resto son workers que sólo escuchan. Se puede forzar
con `--master` / `--worker`. El contenedor se llama `recomp-farm` y se ve con
`podman ps -a`.

---

## 1. Arquitectura

```
                 LAN (192.168.x.x)  —  nada sale a internet
   ┌────────────────────────────────┐
   │ master.sh  (podman, host net)  │
   │  TCP 47824  ──►  slaves        │   conexiones SALIENTES
   └────────────────┬───────────────┘
                    │  (funcionan detrás de NAT)
   ┌────────────────┴───────────┐
   │ slave.sh  (escucha 47824)  │  ... N máquinas, las que sean
   │ podman, LAN-only           │
   └────────────────────────────┘
```

**Por qué al revés (el master sale hacia los slaves):** el master corre en una
VM de GNOME Boxes con red NAT. Desde la LAN no se puede entrar hacia adentro, y
en el host no se puede tocar el port-forwarding. Al revés sí: la VM sale a la
LAN. Cero port-forwarding en el host, cero reglas de firewall en el master.

El master no necesita saber su propia IP ni pregunta nada: escanea la LAN
(subredes detectadas + `192.168.0/1/2.0/24`), prueba `tcp/47824` con un
handshake `TD1 PING` / `TD1 PONG` y guarda los aciertos en
`/workspace/.config/slaves.cache`. Cada job abre una conexión nueva: no hay
estado que se caiga ni reconexiones con backoff.

### Aislamiento

| | slave | master |
|---|---|---|
| filesystem | sólo el volumen `recomp-farm-workspace` en `/workspace` | el mismo volumen `recomp-farm-workspace` en `/workspace` |
| red | `pasta` + nftables: sólo RFC1918 | `--network=host` (sale a la LAN; no publica puertos) |
| internet | **no** | no lo necesita, pero no está bloqueado |
| usuario | rootless, `--userns=keep-id` | rootless, `--userns=keep-id` |

El script se monta **read-only** en `/opt/recomp-farm/`; es el único archivo
del host que ve el contenedor.

### Descubrimiento

El master encuentra slaves solo, sin preguntar ni hardcodear IPs:

1. `TD_SLAVES="ip[:puerto] ..."` o el archivo `/workspace/.config/slaves`
   (una entrada por línea) — si están, se usan tal cual.
2. `TD_SCAN="192.168.5.0/24 ..."` — subredes extra a escanear.
3. Escaneo automático: subredes de las interfaces del contenedor +
   `192.168.0/1/2.0/24`, en paralelo y con timeout corto.
4. Los aciertos quedan en `slaves.cache` y se reintentan primero la próxima vez.

El slave contesta
`TD1 PONG <host> <slots> <puerto> <version> <user> <role>` a un `TD1 PING`.
Si tu LAN no está en los rangos comunes, decilo una vez con `TD_SCAN` o
`TD_SLAVES`; no hace falta tocar el código.

### Protocolo TD1 (v3)

Un job por conexión TCP a `47824`. El master **no escucha**; sólo los workers.

```
TD1 PING <nonce>\n
    -> TD1 PONG <host> <slots> <port> <version> <user> <role>\n   (sin auth)

TD1 ENROLL <secreto>\n
    -> TD1 OK\n
       TD1 ERR bad secret | not enrolled\n

TD1 JOB <nonce> <ts> <auth> <id> <tmo> <b64cwd> <cmdlen> <syncsize> <synchash>\n
    <cmd: cmdlen bytes><tar: syncsize bytes>
    -> TD1 NEEDSECRET\n          (sólo si el worker no tiene secreto guardado)
       TD1 SECRET <secreto>\n
    -> TD1 OK <nonce> <ts> <auth>\n
       <stdout+stderr del job>
       TD1 DONE <nonce> <rc>\n
```

`auth = HMAC-SHA256(secreto, S)`, con `S` en líneas y **sin newline final**:

```
v1
job
<nonce>
<ts>
<id>
<tmo>
<b64cwd>
<cmdlen>
<syncsize>
<synchash>
```

Reglas que hay que respetar si escribís un cliente:

- **Ningún campo de la cabecera puede ir vacío.** El worker la parsea con
  `read`, que colapsa espacios: un `b64cwd` vacío corre todos los campos.
  `b64cwd` es `base64` del cwd, sin saltos de línea.
- `synchash` es el **sha256 del tar** y el worker lo usa como nombre del
  directorio `jobs/<synchash>` (el nombre del campo es engañoso). Sin sync va
  vacío, pero es el último campo, así que no corre a los anteriores.
- Con `syncsize > 0` el worker ignora `b64cwd`, extrae el tar en
  `jobs/<synchash>` y usa ese directorio. El master manda el tar
  **comprimido con gzip**; GNU tar lo detecta solo al extraer, así que un
  cliente que mande tar plano sigue funcionando.
- `{dir}` lo reemplaza el **worker** con su rundir real. En `run` remoto el
  master manda `{dir}` sin tocar; en `build` el comando corre localmente y
  `{dir}` es el cwd del master.
- `TD1 PING` no está autenticado: cualquiera en la LAN puede enumerar host,
  usuario, slots y versión. Cualquiera con el **secreto** puede mandar jobs;
  el HMAC autentica el secreto, no la identidad del master.

---

## 2. Instalación

### 2.1 Imagen (una sola vez, único paso con internet)

En **todas** las máquinas (master y workers) no hay que hacer nada especial: la
primera vez que corras `./recomp-farm.sh`, si la imagen no existe, el script la
construye solo:

```bash
podman build -t localhost/recomp-farm:arch -f Containerfile .
```

Podés correrlo a mano si querés ver el progreso, pero es opcional.

La imagen parte de **`archlinux:base-devel`** (ya trae gcc, make, autotools y
perl) y agrega socat, openssl, nftables, iproute2, `cmake`, `distcc` y
**zig 0.17.1** del repo `extra`. Arch es *rolling*: si reconstruís la imagen
más adelante, zig puede venir en una versión más nueva; lo importante es que
todos los nodos usen la misma imagen.

El `Containerfile` hace `pacman -Syu` porque **Arch no soporta upgrades
parciales** (por ejemplo, cuando OpenSSL pasa de 3 a 4 hay que actualizar todo
lo que linkea contra él). Como parte de `base-devel`, el upgrade solo reescribe
archivos que ya están en la capa base: no vuelve a instalar ~1 GiB de toolchain.
El build se divide en varias capas (upgrade, runtime, zig) para que buildah no
tenga que commitear una sola capa gigante.

Arch usa **glibc** (igual que Fedora/Debian), no musl como Alpine, así que los
objetos de distcc son compatibles con el host y entre nodos.

Sin internet en esa máquina: construila en otra y pasala con

```bash
podman save localhost/recomp-farm:arch | ssh worker podman load
```

### 2.2 Master (VM de GNOME Boxes)

```bash
cd ~/recomp-farm
./master.sh status
```

Nada más. Crea el volumen `recomp-farm-workspace`, genera el secreto en
`/workspace/.config/secret`, escanea la LAN y lista los slaves que encuentre.
No hay contenedor persistente ni hub: cada invocación es un contenedor efímero
que sale a hablar con los slaves.

Para forzar un escaneo nuevo (ignorando la caché):

```bash
./master.sh discover
```

El secreto y la caché viven en el volumen, no en el host:

```bash
podman run --rm -v recomp-farm-workspace:/workspace:Z \
    localhost/recomp-farm:arch cat /workspace/.config/slaves.cache
```

Si querés que el master vea tu árbol de trabajo (para `--sync` o `--local`),
pasalo explícitamente; por defecto **no ve nada del host**:

```bash
TD_MOUNT=$PWD ./master.sh run --sync . -- make -j{slots}
```

### 2.3 Slaves (fierro pelado, sin Boxes)

```bash
cd ~/recomp-farm
./slave.sh
```

Crea el volumen `recomp-farm-workspace`, aplica el firewall LAN-only,
se queda escuchando en `tcp/47824` y se enrola solo con el primer master que lo
contacte (guarda el secreto).

---

## 3. Uso

```bash
# sin argumentos = status (escanear la LAN y listar)
./master.sh

# ¿quién está en la LAN? (usa la caché; si no hay, escanea)
./master.sh status

# forzar un escaneo nuevo de la LAN
./master.sh discover

# correr algo en TODOS los slaves y traer los logs
./master.sh run -- 'uname -a; nproc'

# compilar en todos, cada uno con sus propios cores
./master.sh build -- make -j{slots}

# incluir también esta máquina (el master) en el reparto
./master.sh 80 run --local -- make -j{slots}

# ver el secreto compartido (para copiarlo a mano si hace falta)
./master.sh secret

# cancelar un job del master que quedó colgado (normalmente sale solo)
./master.sh stop

# mandar el árbol de trabajo y correr ahí adentro
TD_MOUNT=$PWD ./master.sh run --sync . -- 'ls -la; ./otomedius-recomp .'
```

### Placeholders

| Placeholder     | Se reemplaza por                                  |
|-----------------|---------------------------------------------------|
| `{slots}`       | núcleos efectivos de ese slave (según su `TD_CPU`)|
| `{total_slots}` | suma de núcleos de todos los slaves               |
| `{dir}`         | directorio de trabajo en ese slave                |
| `{host}`        | nombre del slave                                  |
| `{user}`        | usuario que corre el slave                        |

### Opciones de `run` / `build`

```
--sync DIR      espeja DIR a cada worker antes de correr; {dir} apunta a la copia
                (avisa si el tar supera TD_SYNC_WARN_MB, default 64 MiB)
--cwd DIR       directorio de trabajo en el slave (default: {dir} o /workspace)
--hosts LISTA   sólo esos slaves (nombre o id, separados por coma)
--local         correr también en esta máquina
--timeout SEG   timeout por slave (default 900)
--wait SEG      cuánto esperar a que aparezcan slaves (default 15)
--quiet         sólo mostrar los logs de los que fallaron
```

### Códigos de salida

- `0` — todos los slaves terminaron con 0.
- `1` — al menos uno falló (el log muestra `exit=N` por slave).
- `2` — error de uso / no se encontraron slaves.

Los logs van a **stdout**; los mensajes del master (`[master] ...`) a **stderr**.

---

## 4. Límite de CPU

El porcentaje es sobre **toda la máquina**, no por core.

```bash
./slave.sh          # 100% (sin límite)
./slave.sh 70       # como mucho 70% de esta máquina
./slave.sh --cpu 50 # lo mismo, explícito

./master.sh 80 run --local -- make -j{slots}   # el master aporta al 80%
```

Cómo se aplica, en orden de preferencia:

1. `systemd-run --user --scope -p CPUQuota=...` (cgroup v2, preciso).
2. `cpulimit` (si está instalado).
3. `taskset` (fallback: fija la cantidad de cores equivalente).

En el contenedor Arch (mínimo, sin systemd) el límite cae en `taskset`, que es
exacto en cantidad de cores. Además `{slots}` se calcula con el mismo porcentaje
(`nproc * pct / 100`), así que `make -j{slots}` no sobre-suscribe.

---

## 5. Cómo lo usa la IA agéntica

El contrato es simple:

> **`master.sh run` es un `bash -lc` remoto, en paralelo, que devuelve el log.**

Reglas para el agente:

1. Un comando = un string de shell. Todo lo que va después de `--` se une con
   espacios y se ejecuta con `bash -lc` en cada slave.
2. El comando tiene que ser **no interactivo** y terminar solo. Nada de `vim`,
   `less`, `top`, ni procesos en background que queden vivos.
3. El log completo de cada slave sale por stdout, agrupado y con encabezado
   `===== <host> exit=<N> =====`. Se puede grepear directo.
4. Si el comando necesita archivos, usar `--sync DIR` y referirse a ellos con
   `{dir}` (o rutas relativas, porque el cwd ya es `{dir}`).
5. Para builds, usar `{slots}` en el `-j`. Para tests, usar `--timeout`.
6. No hace falta saber cuántas máquinas hay: `run` le habla a todas las que
   estén conectadas en ese momento.
7. El slave **no tiene internet**. Si el comando intenta bajar algo, va a
   fallar: todo lo que necesite tiene que venir en la imagen o por `--sync`.

Ejemplo real (el smoke test de Otomedius, repartido en toda la casa):

```bash
TD_MOUNT=$PWD ./master.sh run --sync ../.work/oto --timeout 1200 -- '
  SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy \
  OTOMEDIUS_BOOTDBG=1 OTOMEDIUS_QUIT_AT=4700 \
  OTOMEDIUS_TEXDBG=1 OTOMEDIUS_DUMP_FB=/tmp/tex2.ppm OTOMEDIUS_DUMP_AT=4640 \
  ../obj/otomedius-recomp . > /tmp/texrun2.log 2>&1
  echo exit=$?
  grep -c "texture .*<-" /tmp/texrun2.log
'
```

---

## 6. distcc: cuándo sirve y cuándo no

`distcc` reparte **un solo** `make` entre varias máquinas, archivo por archivo.
Es la única forma de acelerar *una* compilación. Pero:

- Necesita llegar al `distccd` de cada slave (puerto 3632). Como el master ya
  sale hacia los slaves, alcanza con publicar `-p 3632:3632` en el slave
  (`./slave.sh --distccd`).
- Todos los nodos necesitan **el mismo compilador y la misma libc**. Ahora todos
  usan la misma imagen Arch (glibc), así que un `.o` compilado por `distccd` en
  cualquier worker linkea igual en el master. Un host con otra libc o distinta
  versión de gcc no es intercambiable.
- No acelera el link final, ni el empaquetado, ni los tests.

Por eso el diseño es híbrido:

| Necesidad                                   | Herramienta        |
|---------------------------------------------|--------------------|
| Acelerar **un** `make` de C/C++             | `distcc`           |
| Correr **varios** tests/builds en paralelo  | `master.sh run`    |
| Probar el binario en varias máquinas        | `master.sh run`    |
| Compilar en máquinas con distinta libc      | `master.sh run` (cada una con su toolchain) |

Para levantar distccd en un slave: `./slave.sh --distccd`.

---

## 7. Red: GNOME Boxes, NAT y firewall

### El master está en una VM de GNOME Boxes (NAT)

Los slaves de la LAN **no pueden** entrar a una VM NAT. Por eso el diseño está
invertido: el master sale a la LAN y abre él las conexiones. No hace falta
port-forwarding en el host ni tocar la VM.

Si igual querés que la VM tenga IP de LAN, podés cambiar la interfaz a
`type='bridge'` desde GNOME Boxes; el master sigue funcionando igual, porque
nunca espera conexiones entrantes.

### Firewall

Sólo en cada **slave** (es el único que recibe conexiones):

```bash
sudo firewall-cmd --add-port=47824/tcp --permanent
sudo firewall-cmd --reload
```

En el master no hay nada que abrir. Si el firewall del slave usa otra zona,
abrí `47824/tcp` en la zona de la LAN.

### Verificar

```bash
./master.sh status          # escanea y lista los slaves
ss -ltnp | grep 47824       # en el slave: el listener
```

---

## 8. Seguridad

- Todo el protocolo va firmado con HMAC-SHA256 usando un secreto compartido
  (`/workspace/.config/secret`, modo 600). Sin el secreto, un slave no se
  registra y un job no se ejecuta.
- El secreto se genera solo en el master y se entrega al slave en el primer
  contacto (trust-on-first-use, como un `ssh` la primera vez). Si no querés eso,
  poné `TD_ENROLL=0` en el master y copiá el archivo a mano.
- Hay ventana de reloj (±5 min) y caché de nonces contra replay.
- **No hay cifrado del tráfico.** Es una LAN de confianza. Si no lo es, corré
  todo dentro de WireGuard.
- Los slaves no ven el filesystem del host y no tienen salida a internet.

---

## 9. Troubleshooting

| Síntoma | Causa / solución |
|---|---|
| El build de la imagen falla | Esa máquina no tiene internet. Construila en otra y pasala con `podman save ... \| podman load`, o corré `podman build -t localhost/recomp-farm:arch -f Containerfile .` a mano. |
| `failed to chown temporary download directory ... Operation not permitted` | Es el sandbox de pacman 7 en un build rootless (`DownloadUser = alpm`). El `Containerfile` ya pasa `--disable-sandbox`; en un Containerfile propio agregalo, o comentá `DownloadUser` en `/etc/pacman.conf`. |
| El build queda "colgado" al final de un `RUN` | Es buildah commiteando una capa grande en rootless (`fuse-overlayfs`/`vfs`). La imagen usa `archlinux:base-devel` y divide el build en capas más chicas para minimizarlo. Si quedó basura de intentos viejos: `podman system df` y, si hace falta, `podman system prune -f`. |
| `installing openssl breaks dependency 'libcrypto.so=3-64'` | Upgrade parcial de Arch (se instaló un paquete sin `-Syu`). El `Containerfile` actual hace `pacman -Syu`; no saques el flag ni instales paquetes sueltos sin actualizar el resto. |
| `could not install the LAN-only firewall` | El contenedor necesita `--cap-add=NET_ADMIN` (ya está en el script). Si tu podman no lo permite, `TD_LAN_ONLY=0`. |
| `no slaves found` | El master no ve el puerto 47824. Revisá el firewall del slave y probá `TD_SLAVES=<ip> ./master.sh status` o `TD_SCAN="192.168.5.0/24" ./master.sh discover`. |
| `master rejected us: TD1 ERR bad auth` | Secretos distintos. Borrá `/workspace/.config/secret` en el slave y reiniciá (se re-enrola). |
| `TD1 ERR clock skew` | Relojes desincronizados más de 5 min. `timedatectl set-ntp true`. |
| El job dice `working directory does not exist` | Usaste `--cwd` con una ruta que no existe en el slave. Usá `--sync`. |
| `exit=124` | Timeout. Subí `--timeout`. |
| El escaneo no encuentra nada | LAN en un rango raro: pasá `TD_SCAN="10.0.0.0/24"` o `TD_SLAVES="ip ..."`. |

---

## 10. Tests

La suite vieja (`tests/run-tests.sh`) apunta a la arquitectura anterior
(hub + discovery UDP) y ya no corre. El worker falso
(`tests/fake-slave.py`) sí habla TD1 v3: valida HMAC, entiende `sync` y
reemplaza `{dir}`.

Smoke test sin podman (el master y el worker en `127.0.0.1`):

```bash
mkdir -p /tmp/td/{cfg,work}
openssl rand -hex 32 > /tmp/td/cfg/secret

python3 tests/fake-slave.py 47924 \
    --secret-file /tmp/td/cfg/secret --workdir /tmp/td/work &

TD_CONFIG_DIR=/tmp/td/cfg TD_SECRET_FILE=/tmp/td/cfg/secret \
TD_WORKDIR=/tmp/td/work TD_SLAVES=127.0.0.1:47924 TD_PORT=47924 \
    bash recomp-farm.sh --internal run --timeout 10 -- 'echo hello; pwd'

# con sync (tar comprimido):
mkdir -p /tmp/td/kit && echo hola > /tmp/td/kit/hello.txt
( cd /tmp/td/kit && tar -czf - . ) | \
TD_CONFIG_DIR=/tmp/td/cfg TD_SECRET_FILE=/tmp/td/cfg/secret \
TD_WORKDIR=/tmp/td/work TD_SLAVES=127.0.0.1:47924 TD_PORT=47924 \
    bash recomp-farm.sh --internal run --sync-name kit --timeout 10 -- \
    'pwd; cat hello.txt'
```

`--internal` es la misma ruta que usa el contenedor; sirve para probar el
protocolo sin podman. El cliente oficial de la granja (`tools/farm.py`, del
repo `otomedius-recomp`) implementa la misma v3.

---

## 11. Archivos

```
recomp-farm.sh         script único: master/worker autodetectado + CLI
Containerfile          imagen Arch Linux con zig 0.17.1 (podman rootless)
config.example.env     plantilla de configuración (opcional)
tests/                 suite end-to-end (pendiente de reescribir)
```

**No hay nada que configurar.** El archivo `/workspace/.config/config.env` es
opcional y sólo sirve para casos raros: subredes de escaneo no estándar
(`TD_SCAN`), slaves fijos (`TD_SLAVES`), desactivar el enrolamiento
(`TD_ENROLL=0`), desactivar el firewall LAN-only (`TD_LAN_ONLY=0`) o cambiar
puertos. Ver `config.example.env`.
