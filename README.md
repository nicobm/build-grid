# podman-distcc

Granja de compilación y pruebas **100% LAN** para el taller de recompilación de
juegos. Un `master.sh` manda comandos a N `slave.sh` y devuelve los logs.

- **Todo corre en podman rootless.** No se usa toolbox en ningún momento.
- Los contenedores **no ven el filesystem del host** (ni `$HOME` ni el proyecto):
  sólo un volumen propio (`slave-workspace` / `master-workspace`).
- Los slaves **no tienen internet**: nftables dentro del contenedor sólo deja
  salir a rangos RFC1918 (la LAN).
- No usa SSH. Los slaves se conectan ellos hacia el master.
- No hay lista fija de máquinas: las que estén corriendo `slave.sh` aparecen solas.
- El límite de CPU lo elegís vos al lanzar el script.

> El repositorio se va a renombrar a **podman-distcc**. Los nombres internos
> (imagen, volúmenes, `~/.config/podman-distcc`) ya usan ese nombre.

---

## 1. Arquitectura

```
                 LAN (192.168.x.x)  —  nada sale a internet
   ┌──────────────────────────────┐
   │ master.sh  (podman, host net)│
   │  TCP 47824  ← slaves         │
   │  UDP 47823  ← discovery      │
   └───────▲──────────▲───────────┘
           │          │   conexiones SALIENTES (funcionan detrás de NAT)
   ┌───────┴───┐  ┌───┴───────┐
   │ slave.sh  │  │ slave.sh  │   ... N máquinas, las que sean
   │ podman    │  │ podman    │
   │ LAN-only  │  │ LAN-only  │
   └───────────┘  └───────────┘
```

**Por qué al revés (el slave conecta al master):** el master corre en una VM de
GNOME Boxes (red NAT). Desde la LAN no se puede entrar hacia adentro. Al revés
sí: la VM sale, y el master contesta por el mismo socket. Cero port-forwarding
en los slaves, cero reglas de firewall en los slaves.

El master mantiene un registro en memoria (archivos en
`/workspace/.state/hub/conn/`) con todos los slaves conectados. Cuando uno se
cae, se desregistra solo y reintenta con backoff (1s, 2s, 4s… hasta 30s).

### Aislamiento

| | slave | master |
|---|---|---|
| filesystem | sólo el volumen `podman-distcc-slave-workspace` en `/workspace` | sólo el volumen `podman-distcc-master-workspace` en `/workspace` |
| red | `slirp4netns` + nftables: sólo RFC1918 | `--network=host` (tiene que aceptar conexiones de la LAN) |
| internet | **no** | no lo necesita, pero no está bloqueado |
| usuario | rootless, `--userns=keep-id` | rootless, `--userns=keep-id` |

El script se monta **read-only** en `/opt/podman-distcc/`; es el único archivo
del host que ve el contenedor.

### Descubrimiento

`slave.sh` busca al master, en este orden:

1. `TD_MASTER=ip` (variable de entorno o `--master ip`).
2. El último master que funcionó (cacheado en `/workspace/.state/master`).
3. `127.0.0.1` (master y slave en la misma máquina).
4. `10.0.2.2` — el gateway de QEMU/GNOME Boxes, o sea **el host de la VM**.
5. Broadcast `255.255.255.255` (funciona con red puenteada).

El master responde a un `TD1 PING` por UDP con `TD1 PONG role=master`. El slave
usa la dirección a la que le pegó, no la que el master cree tener: eso es lo que
hace que funcione a través de NAT.

---

## 2. Instalación

### 2.1 Imagen (una sola vez, único paso con internet)

En **todas** las máquinas (master y slaves) no hay que hacer nada especial: la
primera vez que corras `./master.sh` o `./slave.sh`, si la imagen no existe, el
script la construye solo:

```bash
podman build -t localhost/podman-distcc:alpine -f Containerfile .
```

Podés correrlo a mano si querés ver el progreso, pero es opcional.

La imagen es **Alpine latest** (el último *stable*, no `edge`). Trae bash, socat,
openssl, nftables, coreutils, util-linux y el toolchain (`build-base`, `make`,
`cmake`, `distcc`).

Sin internet en esa máquina: construila en otra y pasala con

```bash
podman save localhost/podman-distcc:alpine | ssh slave podman load
```

### 2.2 Master (VM de GNOME Boxes)

```bash
cd ~/podman-distcc
./master.sh run -- 'uname -a'
```

Nada más. Crea el volumen `podman-distcc-master-workspace`, genera el secreto en
`/workspace/.config/secret`, levanta el hub en un contenedor persistente
(`podman-distcc-master`) y ejecuta el comando adentro.

El hub queda vivo entre invocaciones, así que los slaves no se reconectan cada
vez:

```bash
podman logs -f podman-distcc-master   # logs del hub
./master.sh stop                      # apagarlo
```

Si querés que el master vea tu árbol de trabajo (para `--sync` o `--local`),
pasalo explícitamente; por defecto **no ve nada del host**:

```bash
TD_MOUNT=$PWD ./master.sh run --sync . -- make -j{slots}
```

### 2.3 Slaves (fierro pelado, sin Boxes)

```bash
cd ~/podman-distcc
./slave.sh
```

Crea el volumen `podman-distcc-slave-workspace`, aplica el firewall LAN-only,
encuentra al master, se enrola solo y se queda esperando.

---

## 3. Uso

```bash
# ¿quién está conectado?
./master.sh status

# correr algo en TODOS los slaves y traer los logs
./master.sh run -- 'uname -a; nproc'

# compilar en todos, cada uno con sus propios cores
./master.sh build -- make -j{slots}

# incluir también esta máquina (el master) en el reparto
./master.sh 80 run --local -- make -j{slots}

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

### Opciones de `run` / `build`

```
--sync DIR      espeja DIR a cada slave antes de correr; {dir} apunta a la copia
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
- `2` — error de uso / no hay slaves / no arrancó el hub.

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

En Alpine el límite cae en `taskset` (no hay systemd dentro del contenedor), que
es exacto en cantidad de cores. Además `{slots}` se calcula con el mismo
porcentaje (`nproc * pct / 100`), así que `make -j{slots}` no sobre-suscribe.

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

- Necesita que el master **entre** a los slaves (puerto 3632). Con los slaves en
  `slirp4netns` eso no funciona sin publicar el puerto (`-p 3632:3632`).
- Todos los nodos necesitan **el mismo compilador y la misma libc**. Alpine
  (musl) y Fedora (glibc) no son intercambiables: un `.o` compilado en Alpine no
  linkea contra glibc.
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

Los slaves de la LAN **no pueden** entrar a una VM NAT. Dos soluciones:

**A. Port forwarding (recomendada).** En el host de la VM:

```bash
virsh edit <nombre-de-la-vm>
```

y dentro de `<interface type='user'>` agregar:

```xml
<portForward>
  <range start='47824' to='47824'/>
  <range start='47823' to='47823'/>
</portForward>
```

Después, en cada slave: `TD_MASTER=<ip-del-host-de-la-VM> ./slave.sh`.

**B. Red puenteada.** Cambiar la interfaz de la VM a `type='bridge'`. La VM pasa
a tener IP de la LAN y el broadcast de descubrimiento funciona solo.

### Firewall

Sólo en el **master** (los slaves no reciben conexiones):

```bash
sudo firewall-cmd --add-port=47824/tcp --add-port=47823/udp --permanent
sudo firewall-cmd --reload
```

### Verificar

```bash
./master.sh status          # lista los slaves conectados
ss -ltnp | grep 47824       # el hub escuchando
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
| El build de la imagen falla | Esa máquina no tiene internet. Construila en otra y pasala con `podman save ... \| podman load`, o corré `podman build -t localhost/podman-distcc:alpine -f Containerfile .` a mano. |
| `could not install the LAN-only firewall` | El contenedor necesita `--cap-add=NET_ADMIN` (ya está en el script). Si tu podman no lo permite, `TD_LAN_ONLY=0`. |
| `no slaves connected after 15s` | El slave no encuentra al master. Probá `TD_MASTER=<ip> ./slave.sh` y revisá el firewall del master. |
| `master rejected us: TD1 ERR bad auth` | Secretos distintos. Borrá `/workspace/.config/secret` en el slave y reiniciá (se re-enrola). |
| `TD1 ERR clock skew` | Relojes desincronizados más de 5 min. `timedatectl set-ntp true`. |
| El job dice `working directory does not exist` | Usaste `--cwd` con una ruta que no existe en el slave. Usá `--sync`. |
| `exit=124` | Timeout. Subí `--timeout`. |
| El hub no arranca | `/workspace/.state/hub.log` dentro del volumen del master. |

---

## 10. Tests

No necesitan podman ni una segunda máquina: usan un `socat` de mentira
(`tests/fake-socat.py`) y levantan un hub + dos slaves en localhost.

```bash
./tests/run-tests.sh
```

Cubre: registro de slaves, fan-out, propagación de exit codes, sync con hash,
rechazo de secretos inválidos, límite de CPU y enrolamiento automático.

---

## 11. Archivos

```
master.sh              hub + CLI
slave.sh               worker
Containerfile          imagen Alpine latest (podman rootless)
config.example.env     plantilla de configuración (opcional)
tests/                 suite end-to-end con socat falso
```

**No hay nada que configurar.** El archivo `/workspace/.config/config.env` es
opcional y sólo sirve para casos raros: master detrás de NAT (`TD_MASTER`),
desactivar el enrolamiento (`TD_ENROLL=0`), desactivar el firewall LAN-only
(`TD_LAN_ONLY=0`) o cambiar puertos. Ver `config.example.env`.
