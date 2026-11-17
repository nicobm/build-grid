# toolbox-distcc

Granja de compilación y pruebas **100% LAN** para el taller de recompilación de
juegos. Un `master.sh` (la máquina donde corre OpenCode + la IA agéntica) manda
comandos a N `slave.sh` (las otras máquinas de la casa) y devuelve los logs.

- No usa internet. Nunca. Todo el tráfico es TCP/UDP dentro de la LAN.
- No usa SSH.
- Los slaves **no abren puertos**: se conectan ellos hacia el master.
- No hay una lista fija de máquinas: las que estén corriendo `slave.sh` aparecen
  solas.
- Cada job corre aislado en un contenedor (toolbox o podman rootless).
- El límite de CPU lo elegís vos al lanzar el script.

---

## 1. Arquitectura

```
                 LAN (192.168.x.x)  —  nada sale a internet
   ┌──────────────────────────────┐
   │ master.sh  (hub)             │
   │  TCP 47824  ← slaves         │
   │  UDP 47823  ← discovery      │
   │  + ejecución local opcional  │
   └───────▲──────────▲───────────┘
           │          │   conexiones SALIENTES (funcionan detrás de NAT)
   ┌───────┴───┐  ┌───┴───────┐
   │ slave.sh  │  │ slave.sh  │   ... N máquinas, las que sean
   │ podman    │  │ toolbox   │
   │ alpine    │  │ fedora    │
   └───────────┘  └───────────┘
```

**Por qué al revés (el slave conecta al master):** si los slaves son VMs de
GNOME Boxes (red NAT de QEMU), desde la LAN no se puede entrar hacia adentro.
Al revés sí: la VM sale, y el master le contesta por el mismo socket. Resultado:
cero port-forwarding en las VMs, cero reglas de firewall en los slaves.

El master mantiene un registro en memoria (archivos en `~/.cache/toolbox-distcc/state/hub/conn/`)
con todos los slaves conectados. Cuando uno se cae, se desregistra solo y
reintenta con backoff exponencial (1s, 2s, 4s… hasta 30s).

### Descubrimiento

`slave.sh` busca al master, en este orden:

1. `TD_MASTER=ip` (variable de entorno o `--master ip`).
2. El último master que funcionó (cacheado en `~/.cache/toolbox-distcc/state/master`).
3. `127.0.0.1` (master y slave en la misma máquina).
4. `10.0.2.2` — el gateway de QEMU/GNOME Boxes, o sea **el host de la VM**.
   Si el master corre en ese host, se encuentra solo.
5. Broadcast `255.255.255.255` (funciona con red puenteada).

El master responde a un `TD1 PING` por UDP con `TD1 PONG role=master`. El slave
usa la dirección a la que le pegó, no la que el master cree tener: eso es lo que
hace que funcione a través de NAT.

---

## 2. Instalación

### 2.1 Master (Silverblue → VM de GNOME Boxes → toolbox)

La cadena real es:

```
Silverblue (host)  →  GNOME Boxes VM (Fedora Silverblue)  →  toolbox (build-env)  →  master.sh
```

`master.sh` se re-ejecuta solo dentro del toolbox. Los contenedores de toolbox
usan la red del host (`--network=host`), así que el hub que escucha en
`47824/tcp` dentro del contenedor es el mismo puerto de la VM. Lo único que hay
que resolver es que la LAN llegue a la VM (sección 7).

```bash
git clone <este repo> ~/toolbox-distcc
cd ~/toolbox-distcc
chmod +x master.sh slave.sh
```

No hay nada que configurar: el secreto se genera solo la primera vez que corrés
`master.sh`, y los slaves lo piden en su primer contacto. Dentro de la VM, el
toolbox ya lo tenés; sólo faltan las herramientas:

```bash
toolbox create -c build-env
toolbox run -c build-env sudo dnf install -y socat openssl
```

El master compila **dentro de ese toolbox** cuando usás `--local`, con el mismo
límite de CPU que le pases (`./master.sh 80 run --local -- ...`).

### 2.2 Slaves con podman rootless + Alpine latest

En cada máquina esclava (Silverblue, sin root, sin VM):

```bash
git clone <este repo> ~/toolbox-distcc
cd ~/toolbox-distcc
chmod +x master.sh slave.sh

# construir la imagen UNA vez (único paso que necesita internet)
podman build -t localhost/toolbox-distcc:alpine -f Containerfile.alpine .
# sin internet en esa máquina: construila en otra y pasala con
#   podman save localhost/toolbox-distcc:alpine | ssh slave podman load

# arrancar
./slave.sh
```

Eso es todo. El slave encuentra el master, pide el secreto en el primer contacto
(queda guardado en `~/.config/toolbox-distcc/secret`) y se queda esperando.
Las máquinas de los slaves **no usan GNOME Boxes**: podman corre directo sobre
el fierro.

`slave.sh` detecta podman, entra al contenedor con `--network=host` (para ver la
LAN) y `--userns=keep-id` (para que los archivos en `$HOME` sigan siendo tuyos),
y se queda esperando. **Nunca corre podman como root.**

### 2.3 Slaves con toolbox (Fedora)

```bash
toolbox create -c build-env
toolbox run -c build-env sudo dnf install -y socat openssl distcc gcc gcc-c++ make
./slave.sh
```

`TD_BACKEND=auto` elige toolbox si el contenedor existe, si no podman, si no
corre directo en el host (con un warning).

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
./master.sh run --sync ../.work/oto -- 'ls -la; ./otomedius-recomp .'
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
--cwd DIR       directorio de trabajo en el slave (default: {dir} o $HOME)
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

Además, `{slots}` se calcula con el mismo porcentaje (`nproc * pct / 100`), así
que `make -j{slots}` no sobre-suscribe la máquina. En Alpine el límite cae en
`taskset` (no hay systemd dentro del contenedor), que es exacto en cantidad de
cores.

---

## 5. Cómo lo usa la IA agéntica

Esto es lo que la IA de recompilación tiene que saber. El contrato es simple:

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

Ejemplo real (el smoke test de Otomedius, repartido en toda la casa):

```bash
./master.sh run --sync ../.work/oto --timeout 1200 -- '
  SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy \
  OTOMEDIUS_BOOTDBG=1 OTOMEDIUS_QUIT_AT=4700 \
  OTOMEDIUS_TEXDBG=1 OTOMEDIUS_DUMP_FB=/tmp/tex2.ppm OTOMEDIUS_DUMP_AT=4640 \
  ../obj/otomedius-recomp . > /tmp/texrun2.log 2>&1
  echo exit=$?
  grep -c "texture .*<-" /tmp/texrun2.log
'
```

Ejemplo de build distribuido de verdad (con distcc, ver sección 6):

```bash
eval "$(./master.sh distcc-env)"
make -j"$(nproc)" CC="distcc gcc" CXX="distcc g++"
```

---

## 6. distcc: cuándo sirve y cuándo no

`distcc` reparte **un solo** `make` entre varias máquinas, archivo por archivo.
Es la única forma de acelerar *una* compilación. Pero:

- Necesita que el master **entre** a los slaves (puerto 3632). Detrás de NAT de
  GNOME Boxes eso no funciona sin port-forwarding. Con podman `--network=host`
  en máquinas físicas, sí.
- Todos los nodos necesitan **el mismo compilador y la misma libc**. Fedora
  (glibc) y Alpine (musl) no son intercambiables: un `.o` compilado en Alpine no
  linkea contra glibc. Para compilar el target de Fedora, los slaves tienen que
  ser toolbox Fedora, no Alpine.
- No acelera el link final, ni el empaquetado, ni los tests.

Por eso el diseño es híbrido:

| Necesidad                                   | Herramienta        |
|---------------------------------------------|--------------------|
| Acelerar **un** `make` de C/C++             | `distcc`           |
| Correr **varios** tests/builds en paralelo  | `master.sh run`    |
| Probar el binario en varias máquinas        | `master.sh run`    |
| Compilar en máquinas con distinta libc      | `master.sh run` (cada una con su toolchain) |

Para levantar distccd en un slave:

```bash
./slave.sh --distccd
```

---

## 7. Red: GNOME Boxes, NAT y firewall

### El master está en una VM de GNOME Boxes (NAT)

Los slaves de la LAN **no pueden** entrar a una VM NAT. Dos soluciones:

**A. Port forwarding (recomendada, no toca la red del host).** En el host de la
VM:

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

**B. Red puenteada.** Cambiar la interfaz de la VM a `type='bridge'` con un
bridge del host. La VM pasa a tener IP de la LAN y el broadcast de descubrimiento
funciona solo.

### Firewall

Sólo en el **master** (los slaves no reciben conexiones):

```bash
sudo firewall-cmd --add-port=47824/tcp --add-port=47823/udp --permanent
sudo firewall-cmd --reload
```

Si además usás distcc, en los slaves: `--add-port=3632/tcp`.

### Verificar

```bash
./master.sh status          # lista los slaves conectados
ss -ltnp | grep 47824       # el hub escuchando
```

---

## 8. Seguridad

- Todo el protocolo va firmado con HMAC-SHA256 usando un secreto compartido
  (`~/.config/toolbox-distcc/secret`, modo 600). Sin el secreto, un slave no se
  registra y un job no se ejecuta.
- El secreto se genera solo en el master y se entrega al slave en el primer
  contacto (trust-on-first-use, como un `ssh` la primera vez). Si no querés eso,
  poné `TD_ENROLL=0` en el master y copiá el archivo a mano.
- Hay ventana de reloj (±5 min) y caché de nonces contra replay.
- **No hay cifrado del tráfico.** Es una LAN de confianza. Si no lo es, corré
  todo dentro de WireGuard.
- El secreto no viaja nunca por la red: sólo viajan los HMAC.

---

## 9. Troubleshooting

| Síntoma | Causa / solución |
|---|---|
| `no slaves connected after 15s` | El slave no encuentra al master. Probá `TD_MASTER=<ip> ./slave.sh` y revisá el firewall del master. |
| El slave dice `master rejected us: TD1 ERR bad auth` | Secretos distintos. Copiá `~/.config/toolbox-distcc/secret` del master. |
| `TD1 ERR clock skew` | Relojes desincronizados más de 5 min. `timedatectl set-ntp true`. |
| `socat not found` | `toolbox run -c build-env sudo dnf install -y socat` o reconstruir la imagen Alpine. |
| `no local podman image found` | `podman build -t localhost/toolbox-distcc:alpine -f Containerfile.alpine .` |
| El job dice `working directory does not exist` | Usaste `--cwd` con una ruta que no existe en el slave. Usá `--sync`. |
| `exit=124` | Timeout. Subí `--timeout`. |
| El hub no arranca | `~/.cache/toolbox-distcc/state/hub.log`. |

---

## 10. Tests

No necesitan ni toolbox, ni podman, ni una segunda máquina: usan un `socat` de
mentira (`tests/fake-socat.py`) y levantan un hub + dos slaves en localhost.

```bash
./tests/run-tests.sh
```

Cubre: registro de slaves, fan-out, propagación de exit codes, sync con hash,
rechazo de secretos inválidos y ejecución local.

---

## 11. Archivos

```
master.sh              hub + CLI
slave.sh               worker
Containerfile.alpine   imagen de los slaves (podman rootless)
config.example.env     plantilla de configuración
tests/                 suite end-to-end con socat falso
```

**No hay nada que configurar.** El archivo `~/.config/toolbox-distcc/config.env`
es opcional y sólo sirve para tres casos raros: master detrás de NAT
(`TD_MASTER`), desactivar el enrolamiento (`TD_ENROLL=0`) o cambiar puertos.
Ver `config.example.env`.
