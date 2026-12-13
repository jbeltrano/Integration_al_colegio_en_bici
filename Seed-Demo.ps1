# Creates local demo data for jbeltrano using the UN01 KMZ geometry already
# imported into MongoDB. Run it after the admin/gateway/geoloca stack is up.
$ErrorActionPreference = "Continue"
Set-Location $PSScriptRoot

function Read-EnvValue {
  param([string]$Path, [string]$Name)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  $values = @()
  foreach ($line in [IO.File]::ReadAllLines($Path)) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$' -and $Matches[1] -eq $Name) {
      $values += $Matches[2].Trim().Trim('"', "'")
    }
  }
  if ($values.Count -gt 0) { return $values[-1] }
  return ''
}

$mysqlRootPassword = Read-EnvValue (Join-Path $PSScriptRoot 'adminACB\.env') 'MYSQL_ROOT_PASSWORD'
if (-not $mysqlRootPassword) { $mysqlRootPassword = 'root_mysql_password' }

$today = (Get-Date).ToString("yyyy-MM-dd")
$schoolName = "UNIVERSIDAD NACIONAL DE COLOMBIA SEDE BOGOTA"

function Wait-Database {
  param(
    [string]$Label,
    [scriptblock]$Probe
  )
  for ($attempt = 0; $attempt -lt 90; $attempt++) {
    & $Probe 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { return }
    if ($attempt -eq 0) {
      Write-Host "Esperando $Label..."
    }
    Start-Sleep -Seconds 2
  }
  throw "Timeout esperando $Label."
}

Wait-Database "MySQL acb_routes_db" {
  docker exec acb_mysql_db mysql -uroot "-p$mysqlRootPassword" --batch --skip-column-names -e "SELECT 1 FROM acb_routes_db.routes LIMIT 1"
}
Wait-Database "MySQL acb_users_db" {
  docker exec acb_mysql_db mysql -uroot "-p$mysqlRootPassword" --batch --skip-column-names -e "SELECT 1 FROM acb_users_db.users LIMIT 1"
}
Wait-Database "PostgreSQL trip" {
  docker exec -u postgres acb_postgres_db psql -U postgres -d acb_operation_db -t -c "SELECT 1 FROM trip LIMIT 1"
}

$mysql = @"
INSERT INTO acb_routes_db.schools
  (name, school_code, phone, address, zone, latitude, longitude, active)
VALUES
  ('$schoolName', 'UN01', '3000000000', 'CR 45 CL 44', 'UN',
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
"@

$mysqlOutput = $mysql | docker exec -i acb_mysql_db mysql -uroot "-p$mysqlRootPassword" --batch --skip-column-names 2>&1
if ($LASTEXITCODE -ne 0) {
  $mysqlOutput | Write-Host
  throw "No se pudo crear la ruta demo en MySQL."
}
$idsLine = @($mysqlOutput | Where-Object { $_ -match '^\d+,\d+$' } | Select-Object -Last 1)
if (-not $idsLine) {
  throw "MySQL no devolvió los IDs de la ruta demo."
}
$ids = $idsLine.Split(",")
$route541 = $ids[0]
$pe541 = $ids[1]

$postgres = @"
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
     '$schoolName', '06:00:00', $pe541, 'PE01')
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
"@

$postgresOutput = $postgres | docker exec -i -u postgres acb_postgres_db psql -U postgres -d acb_operation_db -v ON_ERROR_STOP=1 2>&1
if ($LASTEXITCODE -ne 0) {
  $postgresOutput | Write-Host
  throw "No se pudieron crear los viajes demo en PostgreSQL."
}

Write-Host "Datos demo listos para $today"
Write-Host "  Usuario: jbeltrano / guia2026"
Write-Host "  Rutas:   UN01 541"
Write-Host "  Viajes:  hoy (541)"
Write-Host "  Estudiante: pepe preto en PE01 de 541"
