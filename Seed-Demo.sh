#!/usr/bin/env bash
# Creates local demo data for jbeltrano using the UN01 KMZ geometry already
# imported into MongoDB. Run it after the admin/gateway/geoloca stack is up.
#
# Equivalente en bash a Seed-Demo.ps1. Requiere docker y las bases
# acb_mysql_db / acb_postgres_db en ejecucion.
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

today="$(date +%F)"
school_name="UNIVERSIDAD NACIONAL DE COLOMBIA SEDE BOGOTA"
mysql_container="acb_mysql_db"
postgres_container="acb_postgres_db"

mysql_root_password=""
if [ -f ./adminACB/.env ]; then
  mysql_root_password="$(sed -n 's/^[[:space:]]*MYSQL_ROOT_PASSWORD=//p' ./adminACB/.env | tail -n 1 | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")"
fi
mysql_root_password="${mysql_root_password:-root_mysql_password}"

mysql_args=(-uroot "-p${mysql_root_password}" --batch --skip-column-names)
psql_args=(-U postgres -d acb_operation_db -v ON_ERROR_STOP=1)

die() {
  printf '%s\n' "$1" >&2
  exit 1
}

need_running_container() {
  local name="$1"
  local running
  running="$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)"
  if [ -z "$running" ]; then
    die "El contenedor $name no existe. Levanta el stack primero (Start Docker.bat)."
  fi
  if [ "$running" != "true" ]; then
    die "El contenedor $name no esta corriendo. Levanta el stack primero (Start Docker.bat)."
  fi
}

# pg_hba.conf exige peer auth para el usuario postgres: hay que entrar al
# contenedor como ese usuario. Como root, psql rechaza la conexion.
psql_exec() {
  docker exec -i -u postgres "$postgres_container" psql "${psql_args[@]}" "$@"
}

wait_database() {
  local label="$1"
  shift
  local attempt
  for attempt in $(seq 1 90); do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    if [ "$attempt" -eq 1 ]; then
      printf 'Esperando %s...\n' "$label"
    fi
    sleep 2
  done
  die "Timeout esperando $label."
}

command -v docker >/dev/null 2>&1 || die "docker no esta disponible en el PATH."
need_running_container "$mysql_container"
need_running_container "$postgres_container"

wait_database "MySQL acb_routes_db" \
  docker exec "$mysql_container" mysql "${mysql_args[@]}" \
  -e "SELECT 1 FROM acb_routes_db.routes LIMIT 1"
wait_database "MySQL acb_users_db" \
  docker exec "$mysql_container" mysql "${mysql_args[@]}" \
  -e "SELECT 1 FROM acb_users_db.users LIMIT 1"
wait_database "PostgreSQL trip" \
  psql_exec -t -c "SELECT 1 FROM trip LIMIT 1"

mysql_sql="$(cat <<MYSQL_SQL
INSERT INTO acb_routes_db.schools
  (name, school_code, phone, address, zone, latitude, longitude, active)
VALUES
  ('$school_name', 'UN01', '3000000000', 'CR 45 CL 44', 'UN',
   4.639191417711784, -74.08880907713814, 1)
ON DUPLICATE KEY UPDATE
  school_id = LAST_INSERT_ID(school_id),
  name = VALUES(name),
  phone = VALUES(phone),
  address = VALUES(address),
  zone = VALUES(zone),
  latitude = VALUES(latitude),
  longitude = VALUES(longitude),
  active = 1;
SET @school_id = LAST_INSERT_ID();

INSERT INTO acb_routes_db.routes
  (shift_code, route_code, description, school_id, scheduled_start_time,
   guide_main_id, guide_main_name, guide_support_id, guide_support_name, active)
VALUES
  ('541', 'UN01', 'Ruta demo UN01 541', @school_id, '06:00:00',
   9001, 'J. Beltrano', NULL, NULL, 1)
ON DUPLICATE KEY UPDATE
  route_id = LAST_INSERT_ID(route_id),
  description = VALUES(description),
  school_id = VALUES(school_id),
  scheduled_start_time = VALUES(scheduled_start_time),
  guide_main_id = 9001,
  guide_main_name = 'J. Beltrano',
  guide_support_id = NULL,
  guide_support_name = NULL,
  active = 1;
SET @route541 = LAST_INSERT_ID();

INSERT INTO acb_routes_db.meeting_points
  (meeting_point_code, address, latitude, longitude, route_id)
VALUES
  ('PE01', 'EDIFICIO SALMONHA', 4.634770307760775, -74.08579691834107, @route541)
ON DUPLICATE KEY UPDATE
  meeting_point_id = LAST_INSERT_ID(meeting_point_id),
  address = VALUES(address),
  latitude = VALUES(latitude),
  longitude = VALUES(longitude);
SET @pe541 = LAST_INSERT_ID();

INSERT INTO acb_routes_db.meeting_points
  (meeting_point_code, address, latitude, longitude, route_id)
VALUES
  ('PE02', 'CAPILLA UN', 4.633444811162052, -74.0817877725373, @route541)
ON DUPLICATE KEY UPDATE
  meeting_point_id = LAST_INSERT_ID(meeting_point_id),
  address = VALUES(address),
  latitude = VALUES(latitude),
  longitude = VALUES(longitude);

INSERT INTO acb_routes_db.meeting_points
  (meeting_point_code, address, latitude, longitude, route_id)
VALUES
  ('PE03', 'FCE', 4.637525162364398, -74.08057946220067, @route541)
ON DUPLICATE KEY UPDATE
  meeting_point_id = LAST_INSERT_ID(meeting_point_id),
  address = VALUES(address),
  latitude = VALUES(latitude),
  longitude = VALUES(longitude);

INSERT INTO acb_users_db.users
  (user_id, document_type, document_number, name, address, role, active, phone)
VALUES
  (9002, 'NUIP', '1068972260', 'pepe preto', 'Calle 2', 'STUDENT', 1, '3001111111')
ON DUPLICATE KEY UPDATE
  name = VALUES(name), role = 'STUDENT', active = 1, address = VALUES(address), phone = VALUES(phone);

INSERT INTO acb_users_db.students
  (grade, school_shift, section, student_id, school_id)
VALUES
  ('10', 'MORNING', 'b', 9002, @school_id)
ON DUPLICATE KEY UPDATE
  grade = VALUES(grade), school_shift = VALUES(school_shift),
  section = VALUES(section), school_id = VALUES(school_id);

INSERT INTO acb_routes_db.students
  (student_id, name, active, route_id)
VALUES
  (9002, 'pepe preto', 1, @route541)
ON DUPLICATE KEY UPDATE
  name = VALUES(name), active = 1, route_id = VALUES(route_id);

INSERT INTO acb_routes_db.students_meeting_points
  (shift_code, meeting_point_id, student_id)
VALUES
  ('541', @pe541, 9002)
ON DUPLICATE KEY UPDATE meeting_point_id = VALUES(meeting_point_id);

UPDATE acb_routes_db.routes
SET active = 0,
    guide_main_id = NULL,
    guide_main_name = NULL,
    guide_support_id = NULL,
    guide_support_name = NULL
WHERE route_code = 'MM01'
  AND shift_code IN ('541', '542')
  AND guide_main_id = 9001;

SELECT CONCAT(@route541, ',', @pe541);
MYSQL_SQL
)"

if ! mysql_output="$(printf '%s\n' "$mysql_sql" | docker exec -i "$mysql_container" mysql "${mysql_args[@]}" 2>&1)"; then
  printf '%s\n' "$mysql_output" >&2
  die "No se pudo crear la ruta demo en MySQL."
fi

ids_line="$(printf '%s\n' "$mysql_output" | grep -E '^[0-9]+,[0-9]+$' | tail -n 1 || true)"
if [ -z "$ids_line" ]; then
  die "MySQL no devolvió los IDs de la ruta demo."
fi
IFS=',' read -r route541 pe541 <<< "$ids_line"

postgres_sql="$(cat <<POSTGRES_SQL
CREATE TEMP TABLE demo_old_trips AS
SELECT DISTINCT t.trip_id
FROM trip t
JOIN trip_guide_attendance a ON a.trip_id = t.trip_id
WHERE t.trip_date = '$today'
  AND t.route_code_snapshot = 'MM01'
  AND (a.planned_guide_id = 9001 OR a.actual_guide_id = 9001);

CREATE TEMP TABLE demo_old_trip_guides AS
SELECT DISTINCT tg.trip_guide_id
FROM trip_guide_attendance tg
JOIN demo_old_trips old_trip ON old_trip.trip_id = tg.trip_id;

DELETE FROM major_fault
WHERE trip_guide_id IN (SELECT trip_guide_id FROM demo_old_trip_guides);

DELETE FROM minor_fault
WHERE trip_guide_id IN (SELECT trip_guide_id FROM demo_old_trip_guides);

DELETE FROM guide_check_in_attempt
WHERE trip_guide_id IN (SELECT trip_guide_id FROM demo_old_trip_guides);

DELETE FROM trip_event
WHERE trip_id IN (SELECT trip_id FROM demo_old_trips);

DELETE FROM trip_student_attendance
WHERE trip_id IN (SELECT trip_id FROM demo_old_trips);

DELETE FROM trip_guide_attendance
WHERE trip_id IN (SELECT trip_id FROM demo_old_trips);

DELETE FROM trip
WHERE trip_id IN (SELECT trip_id FROM demo_old_trips);

DROP TABLE demo_old_trip_guides;
DROP TABLE demo_old_trips;

WITH trip541 AS (
  INSERT INTO trip
    (route_id, route_code_snapshot, shift_code_snapshot, trip_date,
     school_name_snapshot, scheduled_start_snapshot,
     start_point_id, start_point_code_snapshot)
  VALUES
    ($route541, 'UN01', '541', '$today',
     '$school_name', '06:00:00', $pe541, 'PE01')
  ON CONFLICT (route_id, trip_date) DO UPDATE SET
    route_code_snapshot = EXCLUDED.route_code_snapshot,
    shift_code_snapshot = EXCLUDED.shift_code_snapshot,
    school_name_snapshot = EXCLUDED.school_name_snapshot,
    scheduled_start_snapshot = EXCLUDED.scheduled_start_snapshot,
    start_point_id = EXCLUDED.start_point_id,
    start_point_code_snapshot = EXCLUDED.start_point_code_snapshot,
    actual_start_at = NULL,
    actual_end_at = NULL,
    completion_code = NULL
  RETURNING trip_id
)
INSERT INTO trip_guide_attendance
  (trip_id, assignment_role, planned_guide_id, planned_guide_name_snapshot)
SELECT trip_id, 'MAIN', 9001, 'J. Beltrano' FROM trip541
ON CONFLICT (trip_id, assignment_role) DO UPDATE SET
  planned_guide_id = EXCLUDED.planned_guide_id,
  planned_guide_name_snapshot = EXCLUDED.planned_guide_name_snapshot;
POSTGRES_SQL
)"

if ! postgres_output="$(printf '%s\n' "$postgres_sql" | psql_exec 2>&1)"; then
  printf '%s\n' "$postgres_output" >&2
  die "No se pudieron crear los viajes demo en PostgreSQL."
fi

printf 'Datos demo listos para %s\n' "$today"
printf '  Usuario: jbeltrano / guia2026\n'
printf '  Rutas:   UN01 541\n'
printf '  Viajes:  hoy (541)\n'
printf '  Estudiante: pepe preto en PE01 de 541\n'
