-- ================================================================
-- INTELLIGENT TRAFFIC MONITORING AND DATABASE MANAGEMENT SYSTEM
-- Database: MySQL 8.x
-- ================================================================
-- IMPORTANT:
-- This script DROPS the database with the same name if it already exists.
-- Back up any existing data before running this script.
-- Run the complete script in MySQL Workbench or the MySQL command line.

DROP DATABASE IF EXISTS IntelligentTrafficDB;
CREATE DATABASE IntelligentTrafficDB;
USE IntelligentTrafficDB;

-- ================================================================
-- 1. TABLE CREATION
-- ================================================================

CREATE TABLE Road (
    road_id INT PRIMARY KEY AUTO_INCREMENT,
    road_name VARCHAR(100) NOT NULL,
    road_type VARCHAR(30) NOT NULL,
    city VARCHAR(50) NOT NULL,
    CHECK (road_type IN ('HIGHWAY', 'MAIN ROAD', 'LOCAL ROAD', 'EXPRESSWAY'))
) ENGINE = InnoDB;

CREATE TABLE Intersection (
    intersection_id INT PRIMARY KEY AUTO_INCREMENT,
    road_id INT NOT NULL,
    intersection_name VARCHAR(100) NOT NULL,
    location VARCHAR(150) NOT NULL,
    traffic_level VARCHAR(20) NOT NULL DEFAULT 'MODERATE',
    last_data_received DATETIME NULL,
    CONSTRAINT fk_intersection_road
        FOREIGN KEY (road_id) REFERENCES Road(road_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT chk_intersection_traffic_level
        CHECK (traffic_level IN ('LOW', 'MODERATE', 'HIGH', 'SEVERE'))
) ENGINE = InnoDB;

CREATE TABLE Sensor (
    sensor_id INT PRIMARY KEY AUTO_INCREMENT,
    intersection_id INT NOT NULL,
    sensor_name VARCHAR(100) NOT NULL,
    sensor_type VARCHAR(30) NOT NULL DEFAULT 'VEHICLE_COUNT',
    sensor_status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',
    installed_date DATE NOT NULL DEFAULT (CURRENT_DATE),
    CONSTRAINT fk_sensor_intersection
        FOREIGN KEY (intersection_id) REFERENCES Intersection(intersection_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT chk_sensor_type
        CHECK (sensor_type IN ('VEHICLE_COUNT', 'SPEED', 'CAMERA', 'INFRARED')),
    CONSTRAINT chk_sensor_status
        CHECK (sensor_status IN ('ACTIVE', 'INACTIVE', 'MAINTENANCE'))
) ENGINE = InnoDB;

CREATE TABLE Traffic_Signal (
    signal_id INT PRIMARY KEY AUTO_INCREMENT,
    intersection_id INT NOT NULL UNIQUE,
    signal_name VARCHAR(100) NOT NULL,
    current_state VARCHAR(10) NOT NULL DEFAULT 'RED',
    signal_status VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',
    CONSTRAINT fk_signal_intersection
        FOREIGN KEY (intersection_id) REFERENCES Intersection(intersection_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT chk_signal_state
        CHECK (current_state IN ('RED', 'YELLOW', 'GREEN')),
    CONSTRAINT chk_signal_status
        CHECK (signal_status IN ('ACTIVE', 'INACTIVE', 'FAULT'))
) ENGINE = InnoDB;

CREATE TABLE Traffic_Data (
    traffic_data_id BIGINT PRIMARY KEY AUTO_INCREMENT,
    sensor_id INT NOT NULL,
    recorded_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    vehicle_count INT NOT NULL,
    average_speed DECIMAL(6,2) NULL,
    congestion_level VARCHAR(20) NOT NULL,
    CONSTRAINT fk_traffic_sensor
        FOREIGN KEY (sensor_id) REFERENCES Sensor(sensor_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT chk_vehicle_count CHECK (vehicle_count >= 0),
    CONSTRAINT chk_average_speed CHECK (average_speed IS NULL OR average_speed >= 0),
    CONSTRAINT chk_congestion_level
        CHECK (congestion_level IN ('LOW', 'MODERATE', 'HIGH', 'SEVERE'))
) ENGINE = InnoDB;

CREATE TABLE Signal_Timing (
    timing_id BIGINT PRIMARY KEY AUTO_INCREMENT,
    signal_id INT NOT NULL,
    traffic_data_id BIGINT NOT NULL UNIQUE,
    green_seconds INT NOT NULL,
    yellow_seconds INT NOT NULL DEFAULT 5,
    red_seconds INT NOT NULL,
    cycle_length INT GENERATED ALWAYS AS
        (green_seconds + yellow_seconds + red_seconds) STORED,
    calculated_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT fk_timing_signal
        FOREIGN KEY (signal_id) REFERENCES Traffic_Signal(signal_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_timing_traffic_data
        FOREIGN KEY (traffic_data_id) REFERENCES Traffic_Data(traffic_data_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT chk_green_seconds CHECK (green_seconds BETWEEN 1 AND 180),
    CONSTRAINT chk_yellow_seconds CHECK (yellow_seconds BETWEEN 1 AND 30),
    CONSTRAINT chk_red_seconds CHECK (red_seconds BETWEEN 1 AND 180)
) ENGINE = InnoDB;

-- Helpful indexes for common searches and reports.
CREATE INDEX idx_intersection_name ON Intersection(intersection_name);
CREATE INDEX idx_sensor_status ON Sensor(sensor_status);
CREATE INDEX idx_traffic_recorded_at ON Traffic_Data(recorded_at);
CREATE INDEX idx_traffic_congestion ON Traffic_Data(congestion_level);
CREATE INDEX idx_timing_calculated_at ON Signal_Timing(calculated_at);

-- ================================================================
-- 2. TRIGGERS (create before inserting Traffic_Data)
-- ================================================================

DELIMITER //

-- Trigger 1: Reject traffic data from inactive or maintenance sensors.
CREATE TRIGGER ValidateSensorBeforeTrafficInsert
BEFORE INSERT ON Traffic_Data
FOR EACH ROW
BEGIN
    DECLARE v_sensor_status VARCHAR(20);

    SELECT sensor_status
      INTO v_sensor_status
      FROM Sensor
     WHERE sensor_id = NEW.sensor_id;

    IF v_sensor_status <> 'ACTIVE' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Cannot insert traffic data: sensor is not ACTIVE';
    END IF;
END//

-- Trigger 2: After a traffic record is inserted, automatically calculate
-- an adaptive signal timing record for that intersection's signal.
CREATE TRIGGER CreateAdaptiveSignalTiming
AFTER INSERT ON Traffic_Data
FOR EACH ROW
BEGIN
    DECLARE v_signal_id INT DEFAULT NULL;
    DECLARE v_green INT;
    DECLARE v_red INT;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_signal_id = NULL;

    SELECT ts.signal_id
      INTO v_signal_id
      FROM Sensor se
      JOIN Traffic_Signal ts
        ON ts.intersection_id = se.intersection_id
     WHERE se.sensor_id = NEW.sensor_id
       AND ts.signal_status = 'ACTIVE'
     LIMIT 1;

    IF v_signal_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'No ACTIVE traffic signal exists for this sensor intersection';
    END IF;

    -- More vehicles produce a longer green duration (15 to 90 seconds).
    SET v_green = LEAST(90, GREATEST(15, 15 + FLOOR(NEW.vehicle_count / 5)));
    SET v_red = 120 - v_green - 5;

    INSERT INTO Signal_Timing
        (signal_id, traffic_data_id, green_seconds, yellow_seconds, red_seconds)
    VALUES
        (v_signal_id, NEW.traffic_data_id, v_green, 5, v_red);

    UPDATE Intersection i
    JOIN Sensor se ON se.intersection_id = i.intersection_id
       SET i.last_data_received = NEW.recorded_at,
           i.traffic_level = NEW.congestion_level
     WHERE se.sensor_id = NEW.sensor_id;
END//

-- Trigger 3: Validate every manually inserted/updated timing cycle.
CREATE TRIGGER ValidateSignalTimingBeforeInsert
BEFORE INSERT ON Signal_Timing
FOR EACH ROW
BEGIN
    IF NEW.green_seconds < 1 OR NEW.yellow_seconds < 1 OR NEW.red_seconds < 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'All signal durations must be greater than zero';
    END IF;

    IF (NEW.green_seconds + NEW.yellow_seconds + NEW.red_seconds) > 300 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Total signal cycle cannot exceed 300 seconds';
    END IF;
END//

DELIMITER ;

-- ================================================================
-- 3. SAMPLE DATA INSERTION
-- Insert parent records before child records to satisfy foreign keys.
-- ================================================================

INSERT INTO Road (road_name, road_type, city) VALUES
('NH 65', 'HIGHWAY', 'Hyderabad'),
('Madhapur Main Road', 'MAIN ROAD', 'Hyderabad'),
('Kukatpally Road', 'MAIN ROAD', 'Hyderabad'),
('Tank Bund Road', 'LOCAL ROAD', 'Hyderabad');

INSERT INTO Intersection (road_id, intersection_name, location, traffic_level) VALUES
(1, 'Mehdipatnam Junction', 'Mehdipatnam, Hyderabad', 'MODERATE'),
(2, 'Cyber Towers Junction', 'HITEC City, Hyderabad', 'HIGH'),
(3, 'Kukatpally Crossroads', 'Kukatpally, Hyderabad', 'SEVERE'),
(4, 'Tank Bund Junction', 'Tank Bund, Hyderabad', 'LOW');

INSERT INTO Sensor (intersection_id, sensor_name, sensor_type, sensor_status) VALUES
(1, 'MEHDI-SENSOR-01', 'VEHICLE_COUNT', 'ACTIVE'),
(1, 'MEHDI-CAMERA-01', 'CAMERA', 'ACTIVE'),
(2, 'CYBER-SENSOR-01', 'VEHICLE_COUNT', 'ACTIVE'),
(2, 'CYBER-SPEED-01', 'SPEED', 'ACTIVE'),
(3, 'KUKAT-SENSOR-01', 'VEHICLE_COUNT', 'ACTIVE'),
(4, 'TANKBUND-SENSOR-01', 'INFRARED', 'ACTIVE');

INSERT INTO Traffic_Signal (intersection_id, signal_name, current_state, signal_status) VALUES
(1, 'Mehdipatnam Main Signal', 'RED', 'ACTIVE'),
(2, 'Cyber Towers Main Signal', 'GREEN', 'ACTIVE'),
(3, 'Kukatpally Main Signal', 'RED', 'ACTIVE'),
(4, 'Tank Bund Main Signal', 'GREEN', 'ACTIVE');

-- Each insert automatically creates a corresponding Signal_Timing row.
INSERT INTO Traffic_Data (sensor_id, recorded_at, vehicle_count, average_speed, congestion_level) VALUES
(1, CURRENT_TIMESTAMP - INTERVAL 50 MINUTE, 35, 32.50, 'MODERATE'),
(2, CURRENT_TIMESTAMP - INTERVAL 40 MINUTE, 48, 25.00, 'HIGH'),
(3, CURRENT_TIMESTAMP - INTERVAL 30 MINUTE, 72, 18.50, 'SEVERE'),
(4, CURRENT_TIMESTAMP - INTERVAL 20 MINUTE, 55, 22.00, 'HIGH'),
(5, CURRENT_TIMESTAMP - INTERVAL 10 MINUTE, 90, 12.00, 'SEVERE'),
(6, CURRENT_TIMESTAMP, 18, 40.00, 'LOW');

-- ================================================================
-- 4. VERIFY DATABASE AND SAMPLE RECORDS
-- ================================================================

SHOW TABLES;
SELECT * FROM Road;
SELECT * FROM Intersection;
SELECT * FROM Sensor;
SELECT * FROM Traffic_Signal;
SELECT * FROM Traffic_Data;
SELECT * FROM Signal_Timing;

-- ================================================================
-- 5. PRACTICAL PROJECT OPERATIONS (INSERT / UPDATE / DELETE)
-- Run these operations individually when demonstrating the project.
-- ================================================================

-- Operation 1: Register a new road.
INSERT INTO Road (road_name, road_type, city)
VALUES ('Gachibowli Road', 'MAIN ROAD', 'Hyderabad');

-- Operation 2: Add a new intersection on the newly created road.
INSERT INTO Intersection (road_id, intersection_name, location)
VALUES (5, 'Gachibowli Junction', 'Gachibowli, Hyderabad');

-- Operation 3: Install a new active sensor.
INSERT INTO Sensor (intersection_id, sensor_name, sensor_type, sensor_status)
VALUES (5, 'GACHIBOWLI-SENSOR-01', 'VEHICLE_COUNT', 'ACTIVE');

-- Operation 4: Add a traffic signal for the new intersection.
INSERT INTO Traffic_Signal (intersection_id, signal_name)
VALUES (5, 'Gachibowli Main Signal');

-- Operation 5: Record new vehicle count. Trigger 2 creates signal timing automatically.
INSERT INTO Traffic_Data (sensor_id, vehicle_count, average_speed, congestion_level)
VALUES (7, 65, 20.50, 'HIGH');

-- Operation 6: Update sensor status.
UPDATE Sensor
SET sensor_status = 'MAINTENANCE'
WHERE sensor_id = 2;

-- Operation 7: Update traffic signal state.
UPDATE Traffic_Signal
SET current_state = 'YELLOW'
WHERE signal_id = 1;

-- Operation 8: Update a road name.
UPDATE Road
SET road_name = 'Updated Gachibowli Road'
WHERE road_id = 5;

-- Operation 9: Delete a sensor only if it has no traffic records.
-- This example uses the newly added sensor only after its data exists,
-- so deletion is intentionally demonstrated with a separate unused sensor.
INSERT INTO Sensor (intersection_id, sensor_name, sensor_type, sensor_status)
VALUES (5, 'TEMP-SENSOR-DELETE-DEMO', 'CAMERA', 'INACTIVE');
DELETE FROM Sensor
WHERE sensor_name = 'TEMP-SENSOR-DELETE-DEMO';

-- ================================================================
-- 6. BASIC SELECT QUERIES
-- ================================================================

-- Query 1: Display all roads in Hyderabad.
SELECT * FROM Road WHERE city = 'Hyderabad';

-- Query 2: Find active sensors.
SELECT * FROM Sensor WHERE sensor_status = 'ACTIVE';

-- Query 3: Find sensors that need maintenance.
SELECT * FROM Sensor WHERE sensor_status = 'MAINTENANCE';

-- Query 4: Display traffic records with more than 50 vehicles.
SELECT * FROM Traffic_Data WHERE vehicle_count > 50;

-- Query 5: Display high and severe congestion records.
SELECT * FROM Traffic_Data
WHERE congestion_level IN ('HIGH', 'SEVERE');

-- Query 6: Find vehicle counts between 20 and 60.
SELECT * FROM Traffic_Data
WHERE vehicle_count BETWEEN 20 AND 60;

-- Query 7: Find intersections whose names contain 'Junction'.
SELECT * FROM Intersection
WHERE intersection_name LIKE '%Junction%';

-- Query 8: Find records with average speed below 25 km/h.
SELECT * FROM Traffic_Data
WHERE average_speed < 25;

-- Query 9: Display the latest traffic records first.
SELECT * FROM Traffic_Data
ORDER BY recorded_at DESC;

-- Query 10: Count the number of sensors at each intersection.
SELECT intersection_id, COUNT(*) AS total_sensors
FROM Sensor
GROUP BY intersection_id;

-- ================================================================
-- 7. JOIN QUERIES
-- ================================================================

-- Join 1: Road and its intersections.
SELECT r.road_name, i.intersection_name, i.location
FROM Road r
INNER JOIN Intersection i ON r.road_id = i.road_id;

-- Join 2: Intersections and their sensors.
SELECT i.intersection_name, se.sensor_name, se.sensor_type, se.sensor_status
FROM Intersection i
INNER JOIN Sensor se ON i.intersection_id = se.intersection_id;

-- Join 3: Sensor and traffic records.
SELECT se.sensor_name, td.recorded_at, td.vehicle_count,
       td.average_speed, td.congestion_level
FROM Sensor se
INNER JOIN Traffic_Data td ON se.sensor_id = td.sensor_id;

-- Join 4: Complete traffic details (road, intersection, sensor and traffic data).
SELECT r.road_name, i.intersection_name, se.sensor_name,
       td.recorded_at, td.vehicle_count, td.congestion_level
FROM Traffic_Data td
INNER JOIN Sensor se ON td.sensor_id = se.sensor_id
INNER JOIN Intersection i ON se.intersection_id = i.intersection_id
INNER JOIN Road r ON i.road_id = r.road_id;

-- Join 5: Traffic signal and its adaptive timings.
SELECT ts.signal_name, st.green_seconds, st.yellow_seconds,
       st.red_seconds, st.cycle_length, st.calculated_at
FROM Traffic_Signal ts
INNER JOIN Signal_Timing st ON ts.signal_id = st.signal_id;

-- Join 6: LEFT JOIN - all intersections, including those without sensors.
SELECT i.intersection_name, se.sensor_id, se.sensor_name
FROM Intersection i
LEFT JOIN Sensor se ON i.intersection_id = se.intersection_id;

-- Join 7: LEFT JOIN - all signals, including signals without timing records.
SELECT ts.signal_name, st.timing_id, st.green_seconds, st.red_seconds
FROM Traffic_Signal ts
LEFT JOIN Signal_Timing st ON ts.signal_id = st.signal_id;

-- ================================================================
-- 8. SUBQUERIES
-- ================================================================

-- Subquery 1: Find traffic records with vehicle count above average.
SELECT * FROM Traffic_Data
WHERE vehicle_count > (SELECT AVG(vehicle_count) FROM Traffic_Data);

-- Subquery 2: Find sensors that have generated at least one traffic record.
SELECT sensor_id, sensor_name
FROM Sensor
WHERE sensor_id IN (SELECT sensor_id FROM Traffic_Data);

-- Subquery 3: Find intersections with no sensor installed.
SELECT intersection_id, intersection_name
FROM Intersection i
WHERE NOT EXISTS (
    SELECT 1 FROM Sensor se
    WHERE se.intersection_id = i.intersection_id
);

-- Subquery 4: Find the highest vehicle count recorded at each sensor.
SELECT sensor_id, MAX(vehicle_count) AS maximum_vehicle_count
FROM Traffic_Data
GROUP BY sensor_id;

-- ================================================================
-- 9. VIEWS
-- ================================================================

CREATE VIEW Traffic_Monitoring_View AS
SELECT td.traffic_data_id, r.road_name, i.intersection_name,
       se.sensor_name, td.recorded_at, td.vehicle_count,
       td.average_speed, td.congestion_level
FROM Traffic_Data td
JOIN Sensor se ON td.sensor_id = se.sensor_id
JOIN Intersection i ON se.intersection_id = i.intersection_id
JOIN Road r ON i.road_id = r.road_id;

CREATE VIEW Signal_Performance_View AS
SELECT ts.signal_name, i.intersection_name,
       st.green_seconds, st.yellow_seconds, st.red_seconds,
       st.cycle_length, st.calculated_at
FROM Signal_Timing st
JOIN Traffic_Signal ts ON st.signal_id = ts.signal_id
JOIN Intersection i ON ts.intersection_id = i.intersection_id;

CREATE VIEW Sensor_Status_View AS
SELECT se.sensor_id, se.sensor_name, se.sensor_type,
       se.sensor_status, i.intersection_name, r.road_name
FROM Sensor se
JOIN Intersection i ON se.intersection_id = i.intersection_id
JOIN Road r ON i.road_id = r.road_id;

-- Execute views.
SELECT * FROM Traffic_Monitoring_View;
SELECT * FROM Signal_Performance_View;
SELECT * FROM Sensor_Status_View;

-- ================================================================
-- 10. STORED PROCEDURES (3 EXAMPLES)
-- ================================================================

DELIMITER //

-- Procedure 1 (IN): Get all traffic records for an intersection.
CREATE PROCEDURE GetIntersectionTraffic(IN p_intersection_id INT)
BEGIN
    SELECT i.intersection_name, se.sensor_name, td.recorded_at,
           td.vehicle_count, td.average_speed, td.congestion_level
    FROM Traffic_Data td
    JOIN Sensor se ON td.sensor_id = se.sensor_id
    JOIN Intersection i ON se.intersection_id = i.intersection_id
    WHERE i.intersection_id = p_intersection_id
    ORDER BY td.recorded_at DESC;
END//

-- Procedure 2 (OUT): Return the total number of vehicles recorded.
CREATE PROCEDURE GetTotalVehicleCount(OUT p_total_vehicles BIGINT)
BEGIN
    SELECT COALESCE(SUM(vehicle_count), 0)
      INTO p_total_vehicles
      FROM Traffic_Data;
END//

-- Procedure 3 (IN): Update a sensor's status with validation.
CREATE PROCEDURE UpdateSensorStatus(
    IN p_sensor_id INT,
    IN p_new_status VARCHAR(20)
)
BEGIN
    IF p_new_status NOT IN ('ACTIVE', 'INACTIVE', 'MAINTENANCE') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid sensor status';
    END IF;

    UPDATE Sensor
       SET sensor_status = p_new_status
     WHERE sensor_id = p_sensor_id;

    IF ROW_COUNT() = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Sensor ID not found or status unchanged';
    END IF;
END//

DELIMITER ;

-- Execute stored procedures.
CALL GetIntersectionTraffic(1);
CALL GetTotalVehicleCount(@total_vehicles);
SELECT @total_vehicles AS total_vehicles_recorded;
CALL UpdateSensorStatus(2, 'ACTIVE');

-- ================================================================
-- 11. TRIGGER TESTS
-- ================================================================

-- Test Trigger 1: This should fail because sensor 2 is INACTIVE/MAINTENANCE
-- if you run it before the procedure above reactivates it.
-- UPDATE Sensor SET sensor_status = 'INACTIVE' WHERE sensor_id = 1;
-- INSERT INTO Traffic_Data (sensor_id, vehicle_count, average_speed, congestion_level)
-- VALUES (1, 10, 30, 'LOW');
-- Expected: Cannot insert traffic data: sensor is not ACTIVE.

-- Test Trigger 2: Insert a traffic record; a Signal_Timing row is generated automatically.
INSERT INTO Traffic_Data (sensor_id, vehicle_count, average_speed, congestion_level)
VALUES (1, 80, 15.00, 'SEVERE');
SELECT * FROM Signal_Timing ORDER BY timing_id DESC LIMIT 1;

-- Test Trigger 3: This should fail because the cycle is greater than 300 seconds.
-- INSERT INTO Signal_Timing (signal_id, traffic_data_id, green_seconds, yellow_seconds, red_seconds)
-- VALUES (1, 1, 180, 30, 180);
-- Expected: Total signal cycle cannot exceed 300 seconds.

-- ================================================================
-- 12. TRANSACTIONS
-- ================================================================

-- Transaction 1: Commit a new traffic record and its automatically generated timing.
START TRANSACTION;
INSERT INTO Traffic_Data (sensor_id, vehicle_count, average_speed, congestion_level)
VALUES (3, 42, 28.00, 'MODERATE');
COMMIT;

-- Verify the committed record and trigger-generated timing.
SELECT * FROM Traffic_Data ORDER BY traffic_data_id DESC LIMIT 1;
SELECT * FROM Signal_Timing ORDER BY timing_id DESC LIMIT 1;

-- Transaction 2: Demonstrate ROLLBACK. The signal state returns to its old value.
START TRANSACTION;
UPDATE Traffic_Signal
SET current_state = 'GREEN'
WHERE signal_id = 1;
SELECT * FROM Traffic_Signal WHERE signal_id = 1;
ROLLBACK;

-- Verify that the update was rolled back.
SELECT * FROM Traffic_Signal WHERE signal_id = 1;

-- ================================================================
-- 13. FINAL REPORT QUERIES
-- ================================================================

-- Total vehicles recorded at each intersection.
SELECT i.intersection_name, SUM(td.vehicle_count) AS total_vehicles
FROM Intersection i
JOIN Sensor se ON i.intersection_id = se.intersection_id
JOIN Traffic_Data td ON se.sensor_id = td.sensor_id
GROUP BY i.intersection_id, i.intersection_name
ORDER BY total_vehicles DESC;

-- Average speed and maximum vehicle count at each intersection.
SELECT i.intersection_name,
       ROUND(AVG(td.average_speed), 2) AS average_speed,
       MAX(td.vehicle_count) AS maximum_vehicle_count
FROM Intersection i
JOIN Sensor se ON i.intersection_id = se.intersection_id
JOIN Traffic_Data td ON se.sensor_id = td.sensor_id
GROUP BY i.intersection_id, i.intersection_name;

-- Congestion summary.
SELECT congestion_level, COUNT(*) AS number_of_records,
       SUM(vehicle_count) AS total_vehicles
FROM Traffic_Data
GROUP BY congestion_level
ORDER BY total_vehicles DESC;

-- Latest adaptive signal timing for each signal.
SELECT ts.signal_name, st.green_seconds, st.yellow_seconds,
       st.red_seconds, st.cycle_length, st.calculated_at
FROM Signal_Timing st
JOIN Traffic_Signal ts ON st.signal_id = ts.signal_id
WHERE st.calculated_at = (
    SELECT MAX(st2.calculated_at)
    FROM Signal_Timing st2
    WHERE st2.signal_id = st.signal_id
);

-- Final database verification.
SHOW TABLES;
SELECT COUNT(*) AS road_count FROM Road;
SELECT COUNT(*) AS intersection_count FROM Intersection;
SELECT COUNT(*) AS sensor_count FROM Sensor;
SELECT COUNT(*) AS traffic_data_count FROM Traffic_Data;
SELECT COUNT(*) AS signal_count FROM Traffic_Signal;
SELECT COUNT(*) AS timing_count FROM Signal_Timing;

-- =========================== END ================================
