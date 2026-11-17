# Handover — podman-distcc (repo `nicobm/toolbox-distcc`)

Sesión cerrada. Esto es lo que hay, lo que falta y cómo seguir.

---

## 1. Objetivo

Granja de compilación distribuida con **distcc** en una LAN de máquinas Fedora
Silverblue con Podman. `master.sh` orquesta y **descubre los slaves solo**, sin
que nadie escriba IPs a mano ni las pida por teclado.

Restricciones duras del usuario:

- **Nada de toolbox.** Todo es Podman rootless. El README ya no debe mencionar
  toolbox.
- El master corre en una **VM de GNOME Boxes con NAT** (IP `10.0.2.15/24`).
  El host de la VM tiene `192.168.1.117/24`.
- **No se puede tocar el port-forwarding del host** (Boxes es flatpak, no hay
  `virsh`). La LAN **no puede entrar** a la VM.
- Los contenedores **no ven el filesystem del host** ni `$HOME`.
- Los slaves son **sólo LAN**: sin internet.
- El master **no debe hardcodear su propia IP** ni preguntar ninguna IP.
- Imagen base: `alpine:latest` (stable), no `edge`.

---

## 2. Decisión de arquitectura (la clave)

Como la LAN no puede entrar a la VM NAT, **se invirtió el flujo**:

> El **master sale** hacia los slaves. Cada slave **escucha** en `tcp/47824`.

- Master → slave: una conexión TCP nueva por job. Sin hub persistente, sin
  reconexiones, sin estado que se caiga.
- El master **escanea la LAN** para encontrar slaves: subredes detectadas por
  `ip -4 -o addr` + `192.168.0/1/2.0/24` por defecto, en paralelo
  (`TD_SCAN_WORKERS=128`, `TD_SCAN_TIMEOUT=2`).
- Handshake de descubrimiento: `TD1 PING <nonce>` → `TD1 PONG <host> <slots>
  <puerto> <version>`.
- Los aciertos se cachean en `/workspace/.config/slaves.cache`.
- Overrides: `TD_SLAVES="ip[:puerto] ..."`, archivo
  `/workspace/.config/slaves`, `TD_SCAN="subred ..."`.
- Secreto **TOFU**: en el primer contacto el slave responde `TD1 NEEDSECRET`, el
  master le manda el secreto y el slave lo guarda. Después todo va firmado con
  HMAC-SHA256.

---

## 3. Protocolo (para no romperlo)

Cabecera del master:

```
TD1 JOB <nonce> <ts> <auth> <id> <tmo> <b64cwd> <cmdlen> <syncsize> <synchash>
```

- `auth = HMAC-SHA256(secret, "v1\njob\n<nonce>\n<ts>\n<id>\n<tmo>\n<b64cwd>\n<cmdlen>\n<syncsize>\n<synchash>")`.
- Inmediatamente después de la cabecera van `cmdlen` bytes de comando y, si
  `syncsize > 0`, `syncsize` bytes del tar.
- Respuesta del slave: `TD1 OK <nonce> <ts> <auth>` (o `TD1 NEEDSECRET` primero).
- Luego el stdout/stderr del comando, y al final `TD1 DONE <nonce> <rc>`.
- **Ojo:** el master matchea `"TD1 OK "*` **con espacio final**. Un `TD1 OK`
  pelado cae en la rama de error. El slave manda `TD1 OK <nonce> <ts> <auth>`,
  así que está bien; los fakes tienen que respetarlo.

Detalles verificados a mano:

- `read` de bash sobre un pipe/socket **no sobre-lee**: después de leer la
  cabecera, el payload queda intacto para `head -c`.
- Cerrar el socket con `exec 3>&-` fue lo que arregló lecturas colgadas del
  master; no volver a `exec 3<&-` mezclado con escrituras.

---

## 4. Estado actual

### Funciona y está probado (smoke test real)

Con un slave falso en `127.0.0.1:47924`:

```bash
python3 tests/fake-slave.py 47924 --host fakeslave --slots 8 &
TD_NO_CONTAINER=1 TD_CONFIG_DIR=/tmp/tdcfg \
  TD_SLAVES=127.0.0.1:47924 TD_PORT=47924 ./master.sh status
```

Resultados verificados:

| Comando | Resultado |
|---|---|
| `status` | `fakeslave 8 47924 2.0.0`, rc=0 |
| `run -- 'echo hello-{host} slots={slots}'` | `hello-fakeslave slots=8`, rc=0 |
| `build -- 'echo building on {host}'` | `building on fakeslave`, rc=0 |
| `distcc-env` | `DISTCC_HOSTS="127.0.0.1:3632"`, rc=0 |
| `run -- 'exit 7'` | `exit=7`, rc=1 (propaga el código) |

`bash -n master.sh` y `bash -n slave.sh` pasan.

### Archivos

| Archivo | Estado |
|---|---|
| `master.sh` | Reescrito: escaneo LAN, protocolo, TOFU, comandos `status\|discover\|run\|build\|distcc-env\|secret`, placeholders `{slots}/{total_slots}/{dir}/{host}`, opciones `--sync/--cwd/--hosts/--local/--timeout/--wait/--quiet`. |
| `slave.sh` | Escucha en `tcp/47824`, `handle_job`, TOFU, `--status` con `host/slots/port/cpu/version`, `--distccd` opcional. |
| `tests/fake-slave.py` | **Nuevo.** Slave falso en Python para probar sin Podman. |
| `README.md` | Actualizado a Podman-only, master-sale-a-la-LAN, escaneo, sin port-forwarding, sin `virsh`. |
| `config.example.env` | Actualizado: `TD_SCAN`, `TD_SLAVES`, `TD_SLAVES_CACHE`, `TD_PORT`, `TD_DISTCC_PORT`; fuera `TD_DISCOVER_PORT` y `TD_MASTER`. |
| `Containerfile` | Alpine latest, `apk add --no-chown`, toolchain + distcc. Sin cambios. |
| `tests/run-tests.sh` | **VIEJO.** Apunta a la arquitectura anterior (hub + discovery UDP + `fake-socat.py`). No corre contra este diseño. |

### Pendiente

1. **Reescribir `tests/run-tests.sh`** para el protocolo nuevo. Que:
   - levante `tests/fake-slave.py` en `127.0.0.1:47924`;
   - use `TD_NO_CONTAINER=1 TD_CONFIG_DIR=$TMP TD_SLAVES=127.0.0.1:47924 TD_PORT=47924`;
   - cubra `status`, `run`, `build`, `distcc-env`, propagación de exit codes,
     `--sync` con hash, y rechazo de auth inválida.
   - Borrar `tests/fake-socat.py` cuando la suite nueva esté verde.
2. **Prueba real en la LAN**: dos máquinas con `./slave.sh` y un
   `./master.sh status` desde la VM. Verificar que el escaneo encuentra las IPs
   y que el TOFU guarda el secreto en el slave.
3. **distccd real**: `./slave.sh --distccd` publica `3632`; probar un
   `make -j` con `DISTCC_HOSTS` del master contra slaves reales. Recordar que
   Alpine (musl) no linkea contra glibc: para objetos portables, `-static`, o
   usar `run` con el toolchain de cada máquina.
4. **Renombrar el repo** a `podman-distcc` (lo hace el usuario a mano en
   GitHub). Los nombres internos (imagen, volúmenes, `~/.config/podman-distcc`)
   ya usan ese nombre.

---

## 5. Gotchas

- **Podman 6.1.3** en Silverblue ya no tiene slirp4netns: el slave usa
  `--network=pasta`. El master usa `--network=host` (dentro de la VM, para salir
  a la LAN; no publica puertos).
- El master **no escucha** nada. Sólo el slave escucha. Firewall: abrir
  `47824/tcp` **en el slave**, no en el master.
- El escaneo por defecto tarda ~2 s por host y va en paralelo. Si la LAN no es
  `192.168.x`, usar `TD_SCAN` o `TD_SLAVES`.
- El secreto vive en el volumen, no en el host:
  `/workspace/.config/secret`. Para verlo: `./master.sh secret`.
- `TD_NO_CONTAINER=1` corre los scripts directamente (sin Podman), útil para
  tests y para debug en el host.
- El repo está en la rama `master`. El push anterior se hizo con un token
  inline en la URL; si `git push origin master` falla por auth, hay que
  reautenticar (no reutilizar el token viejo).

---

## 6. Primeros comandos de la próxima sesión

```bash
cd "/var/home/vm/Proyectos/SALA DE TRABAJO/toolbox-distcc"
git log --oneline -3
bash -n master.sh && bash -n slave.sh && echo ok

# smoke test
python3 tests/fake-slave.py 47924 --host fakeslave --slots 8 &
TD_NO_CONTAINER=1 TD_CONFIG_DIR=/tmp/tdcfg TD_SLAVES=127.0.0.1:47924 \
  TD_PORT=47924 ./master.sh status
pkill -f "fake-slave.py 47924"
```

Después: reescribir `tests/run-tests.sh` y probar en la LAN real.
