# Integration_al_colegio_en_bici

Stack local completo de Al Colegio en Bici: admin (microservicios Java), geolocalizacion (Python + Go + MongoDB + Redis), gateway (Node + HAProxy), web admin (Next.js + BFF) y app de guias (Vite + Nginx), con TLS local.

## Requisitos

- Docker Desktop o Docker Engine con Compose v2.
- JDK 21+ con `keytool` en el PATH.
- OpenSSL (Git for Windows lo incluye; en Linux suele venir instalado).
- `curl`.
- Windows: PowerShell 5.1+.
- Linux/macOS: `bash`.

## Clonar el workspace

Los cinco repositorios deben quedar como carpetas hermanas:

```sh
git clone https://github.com/jacordobah/adminACB.git
git clone https://github.com/A-OrtizC/gatewayACB.git
git clone https://github.com/jacordobah/presentationACB.git
git clone https://github.com/jacordobah/geolocaACB.git
git clone https://github.com/dfquintero/webadminACB.git
```

Si ya tienes las carpetas, omite este paso.

## Arranque en un solo paso

### Windows

```powershell
.\Start-ACB.ps1
```

O doble clic en `Start-ACB.cmd` (o en `Start Docker.bat`, que delega al mismo script).

### Linux / macOS

```bash
chmod +x Start-ACB.sh
./Start-ACB.sh
```

Tambien puedes ejecutarlo sin dar permisos de ejecucion:

```bash
bash Start-ACB.sh
```

El script es idempotente:

1. Crea los `.env` que falten, incluido `webadminACB/apps/bff/.env` para desarrollo local del BFF.
2. Genera y sincroniza los secretos de sesion, GPS y JWT.
3. Unifica `ACB_TLS_DIR` y reutiliza o genera los certificados de desarrollo y el `truststore.p12`.
4. Crea la red Docker `acb-net`.
5. Inicializa automaticamente las replicas MySQL de `adminACB` antes de arrancar sus microservicios.
6. Levanta los cinco stacks en orden, reutilizando las imagenes existentes.
7. Espera contenedores y endpoints HTTPS.
8. Carga los datos demo.

Los datos se conservan entre arranques normales. Solo `-Reset` / `--reset` borra contenedores y volumenes.

## URLs

| Servicio      | URL                                  |
| ------------- | ------------------------------------ |
| App de guias  | https://localhost:8443               |
| Web admin     | https://localhost:8280               |
| API Gateway   | https://localhost:5062/api/v1/health |

Credenciales demo: `jbeltrano` / `guia2026`.

La CA local queda en el directorio `ACB_TLS_DIR` configurado en los `.env` (en este equipo, `%LOCALAPPDATA%\ACB\tls-dev-renewed`). El script imprime la ruta exacta al terminar. Para evitar advertencias del navegador, confia manualmente en ese `ca.crt`.

## Opciones

| Windows                        | Linux/macOS              | Descripcion                                                    |
| ------------------------------ | ------------------------ | -------------------------------------------------------------- |
| `.\Start-ACB.ps1 -Reset`       | `./Start-ACB.sh --reset` | Borra contenedores y volumenes antes de arrancar. Destructivo. |
| `.\Start-ACB.ps1 -Rebuild`     | `./Start-ACB.sh --rebuild` | Reconstruye las imagenes antes de arrancar.                  |
| `.\Start-ACB.ps1 -SkipSeed`    | `./Start-ACB.sh --skip-seed` | No carga los datos demo.                                  |
| `.\Start-ACB.ps1 -Tunnel`      | `./Start-ACB.sh --tunnel` | Levanta los tuneles de Cloudflare de la app y del web admin.  |
| `.\Start-ACB.ps1 -Stop`        | `./Start-ACB.sh --stop`   | Detiene los cinco stacks sin borrar datos.                    |
| `.\Start-ACB.ps1 -PrepareOnly` | `./Start-ACB.sh --prepare-only` | Prepara TLS y valida los Compose sin arrancar contenedores. |
| `.\Start-ACB.ps1 -TlsDirectory <ruta>` | `./Start-ACB.sh --tls-dir <ruta>` | Usa otro directorio para los certificados. |

Ejemplos:

```powershell
.\Start-ACB.ps1 -Stop
.\Start-ACB.ps1 -Reset
.\Start-ACB.ps1 -Rebuild -SkipSeed
```

```bash
./Start-ACB.sh --stop
./Start-ACB.sh --reset
./Start-ACB.sh --rebuild --skip-seed
```

## Seed manual

Si el stack ya esta arriba y solo quieres recargar los datos demo:

```powershell
.\Seed-Demo.cmd
```

```bash
bash Seed-Demo.sh
```

El seed lee `MYSQL_ROOT_PASSWORD` desde `adminACB/.env` y es idempotente.

## Notas

- El `.env` de `webadminACB/apps/bff` se genera con los mismos secretos de sesion que `webadminACB/.env` y las URLs TLS locales. Para `npm run dev:bff`, exporta antes `NODE_EXTRA_CA_CERTS` apuntando a `<ACB_TLS_DIR>/ca.crt`; Node no lo lee desde el `.env`.
- La primera ejecucion puede tardar varios minutos: los servicios Java compilan con Maven al arrancar.
- Si cambias los puertos en los `.env`, los scripts los respetan para las comprobaciones de la app de guias y del web admin.
- Las replicas MySQL de `adminACB` se inicializan y verifican solas en cada arranque. `-Reset` / `--reset` tambien las vuelve a inicializar; no hay que ejecutar ningun bootstrap manual.
- Si el web admin o la app de guias muestran errores de BFF o gateway, revisa primero el estado del bootstrap:
  ```powershell
  docker compose -f adminACB/docker-compose.yml ps -a
  docker compose -f adminACB/docker-compose.yml logs acb_mysql_replication_bootstrap
  ```
- Logs de un servicio: `docker logs -f <contenedor>`.
- Para ejecutar solo un componente, consulta el README de cada carpeta; el arranque completo del workspace siempre es `Start-ACB`.
