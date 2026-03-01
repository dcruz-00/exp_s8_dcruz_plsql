-- Trigger que sincroniza TOTAL_CONSUMOS ante INSERT, UPDATE o DELETE en CONSUMO
CREATE OR REPLACE TRIGGER tr_actualiza_total_consumos
AFTER INSERT OR UPDATE OR DELETE ON consumo
FOR EACH ROW
DECLARE
    v_existe NUMBER;
BEGIN
    IF INSERTING THEN
        SELECT COUNT(*) INTO v_existe FROM total_consumos WHERE id_huesped = :NEW.id_huesped;
        IF v_existe > 0 THEN
            UPDATE total_consumos SET monto_consumos = monto_consumos + :NEW.monto WHERE id_huesped = :NEW.id_huesped;
        ELSE
            INSERT INTO total_consumos (id_huesped, monto_consumos) VALUES (:NEW.id_huesped, :NEW.monto);
        END IF;
    ELSIF UPDATING THEN
        UPDATE total_consumos SET monto_consumos = monto_consumos + (:NEW.monto - :OLD.monto) WHERE id_huesped = :NEW.id_huesped;
    ELSIF DELETING THEN
        UPDATE total_consumos SET monto_consumos = monto_consumos - :OLD.monto WHERE id_huesped = :OLD.id_huesped;
    END IF;
END tr_actualiza_total_consumos;
/


-- Bloque de pruebas: INSERT consumo huesped 340006, DELETE consumo 11473, UPDATE consumo 10688
DECLARE
    v_ultimo_id consumo.id_consumo%TYPE;
BEGIN
    SELECT MAX(id_consumo) INTO v_ultimo_id FROM consumo;
    INSERT INTO consumo (id_consumo, id_reserva, id_huesped, monto) VALUES (v_ultimo_id + 1, 1587, 340006, 150);
    DELETE FROM consumo WHERE id_consumo = 11473;
    UPDATE consumo SET monto = 95 WHERE id_consumo = 10688;
    COMMIT;
EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK;
        DBMS_OUTPUT.PUT_LINE('ERROR: ' || SQLERRM);
END;
/


-- Package con funcion que calcula el monto de tours del huesped y variable publica para uso externo
CREATE OR REPLACE PACKAGE pkg_hotel AS
    v_monto_tours NUMBER;
    FUNCTION fn_tours_huesped(p_id_huesped IN huesped_tour.id_huesped%TYPE) RETURN NUMBER;
END pkg_hotel;
/

CREATE OR REPLACE PACKAGE BODY pkg_hotel AS
    -- Suma valor_tour * num_personas por cada tour tomado; retorna 0 si no hay tours
    FUNCTION fn_tours_huesped(p_id_huesped IN huesped_tour.id_huesped%TYPE)
        RETURN NUMBER
    IS
        v_total NUMBER := 0;
    BEGIN
        SELECT NVL(SUM(t.valor_tour * ht.num_personas), 0)
        INTO v_total
        FROM huesped_tour ht
        JOIN tour t ON ht.id_tour = t.id_tour
        WHERE ht.id_huesped = p_id_huesped;
        RETURN v_total;
    EXCEPTION
        WHEN OTHERS THEN RETURN 0;
    END fn_tours_huesped;
END pkg_hotel;
/


-- Retorna el nombre de la agencia del huesped; en error registra en REG_ERRORES y retorna 'NO REGISTRA AGENCIA'
CREATE OR REPLACE FUNCTION fn_agencia_huesped(p_id_huesped IN huesped.id_huesped%TYPE)
    RETURN VARCHAR2
IS
    v_nom_agencia agencia.nom_agencia%TYPE;
    v_msg_error   VARCHAR2(300);
    v_sqlerrm     VARCHAR2(300);
BEGIN
    SELECT a.nom_agencia INTO v_nom_agencia
    FROM huesped h
    JOIN agencia a ON h.id_agencia = a.id_agencia
    WHERE h.id_huesped = p_id_huesped;
    RETURN v_nom_agencia;
EXCEPTION
    WHEN OTHERS THEN
        v_sqlerrm   := SQLERRM;
        v_msg_error := 'Error en la funcion FN AGENCIA al recuperar la agencia del huesped con id ' || p_id_huesped;
        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error) VALUES (sq_error.NEXTVAL, v_msg_error, v_sqlerrm);
        RETURN 'NO REGISTRA AGENCIA';
END fn_agencia_huesped;
/


-- Retorna el monto total de consumos desde TOTAL_CONSUMOS; ante error registra en REG_ERRORES y retorna 0
CREATE OR REPLACE FUNCTION fn_consumos_huesped(p_id_huesped IN total_consumos.id_huesped%TYPE)
    RETURN NUMBER
IS
    v_monto     total_consumos.monto_consumos%TYPE;
    v_msg_error VARCHAR2(300);
    v_sqlerrm   VARCHAR2(300);
BEGIN
    SELECT monto_consumos INTO v_monto FROM total_consumos WHERE id_huesped = p_id_huesped;
    RETURN NVL(v_monto, 0);
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        v_sqlerrm   := SQLERRM;
        v_msg_error := 'Error en la funcion FN CONSUMOS al recuperar los consumos del cliente con Id ' || p_id_huesped;
        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error) VALUES (sq_error.NEXTVAL, v_msg_error, v_sqlerrm);
        RETURN 0;
    WHEN OTHERS THEN
        v_sqlerrm   := SQLERRM;
        v_msg_error := 'Error en la funcion FN CONSUMOS al recuperar los consumos del cliente con Id ' || p_id_huesped;
        INSERT INTO reg_errores (id_error, nomsubprograma, msg_error) VALUES (sq_error.NEXTVAL, v_msg_error, v_sqlerrm);
        RETURN 0;
END fn_consumos_huesped;
/


-- Retorna la capacidad de personas segun tipo de habitacion: S=1, D=2, T=3, C=4, SE/SP=2
CREATE OR REPLACE FUNCTION fn_capacidad_habitacion(p_tipo IN habitacion.tipo_habitacion%TYPE)
    RETURN NUMBER
IS
BEGIN
    RETURN CASE p_tipo
        WHEN 'S'  THEN 1
        WHEN 'D'  THEN 2
        WHEN 'T'  THEN 3
        WHEN 'C'  THEN 4
        WHEN 'SE' THEN 2
        WHEN 'SP' THEN 2
        ELSE 1
    END;
END fn_capacidad_habitacion;
/

-- Procedimiento principal que calcula y almacena el cobro de huespedes con salida en la fecha indicada
CREATE OR REPLACE PROCEDURE sp_cobranza_diaria(
    p_fecha_proceso IN DATE,
    p_tipo_cambio   IN NUMBER
)
IS
    v_id_huesped     huesped.id_huesped%TYPE;
    v_nombre         VARCHAR2(60);
    v_agencia        VARCHAR2(40);
    v_id_reserva     reserva.id_reserva%TYPE;
    v_estadia        reserva.estadia%TYPE;
    v_alojamiento    NUMBER := 0;
    v_consumos       NUMBER := 0;
    v_tours          NUMBER := 0;
    v_personas       NUMBER := 0;
    v_valor_personas NUMBER := 0;
    v_subtotal       NUMBER := 0;
    v_pct_consumos   NUMBER := 0;
    v_desc_consumos  NUMBER := 0;
    v_desc_agencia   NUMBER := 0;
    v_total          NUMBER := 0;

    -- Cursor que obtiene los huespedes cuya fecha de salida es p_fecha_proceso
    CURSOR cur_huespedes IS
        SELECT r.id_reserva, r.id_huesped,
               INITCAP(h.appat_huesped) || ' ' || INITCAP(h.nom_huesped) AS nombre,
               r.estadia
        FROM reserva r
        JOIN huesped h ON r.id_huesped = h.id_huesped
        WHERE r.ingreso + r.estadia = p_fecha_proceso;

BEGIN
    -- Limpiar tablas de resultado y errores para permitir re-ejecucion del proceso
    DELETE FROM detalle_diario_huespedes;
    DELETE FROM reg_errores;

    FOR reg IN cur_huespedes LOOP

        v_alojamiento := 0; v_consumos := 0; v_tours := 0; v_personas := 0;
        v_valor_personas := 0; v_subtotal := 0; v_pct_consumos := 0;
        v_desc_consumos := 0; v_desc_agencia := 0; v_total := 0;

        v_id_huesped := reg.id_huesped;
        v_id_reserva := reg.id_reserva;
        v_estadia    := reg.estadia;
        v_nombre     := reg.nombre;

        -- Alojamiento = (valor_habitacion + valor_minibar) * estadia. personas segun tipo de habitacion
        FOR hab IN (
            SELECT h.tipo_habitacion, h.valor_habitacion, h.valor_minibar
            FROM detalle_reserva dr
            JOIN habitacion h ON dr.id_habitacion = h.id_habitacion
            WHERE dr.id_reserva = v_id_reserva
        ) LOOP
            v_alojamiento := v_alojamiento + ((hab.valor_habitacion + hab.valor_minibar) * v_estadia);
            v_personas    := v_personas + fn_capacidad_habitacion(hab.tipo_habitacion);
        END LOOP;

        -- Valor por persona: $35.000 CLP convertido a USD segun tipo de cambio
        v_valor_personas := (v_personas * 35000) / p_tipo_cambio;

        v_consumos := fn_consumos_huesped(v_id_huesped);

        -- Tours calculados via package; se registran en detalle pero no se suman al total
        pkg_hotel.v_monto_tours := pkg_hotel.fn_tours_huesped(v_id_huesped);
        v_tours := pkg_hotel.v_monto_tours;

        v_agencia  := fn_agencia_huesped(v_id_huesped);

        -- Subtotal = alojamiento + consumos + valor por persona
        v_subtotal := v_alojamiento + v_consumos + v_valor_personas;

        -- Descuento consumos segun tramo de la tabla TRAMOS_CONSUMOS
        BEGIN
            SELECT pct INTO v_pct_consumos FROM tramos_consumos WHERE v_consumos BETWEEN vmin_tramo AND vmax_tramo;
        EXCEPTION
            WHEN OTHERS THEN v_pct_consumos := 0;
        END;
        v_desc_consumos := v_subtotal * (v_pct_consumos / 100);

        -- Descuento agencia del 12% sobre el subtotal, aplica solo para 'VIAJES ALBERTI'
        IF UPPER(v_agencia) = 'VIAJES ALBERTI' THEN
            v_desc_agencia := v_subtotal * 0.12;
        ELSE
            v_desc_agencia := 0;
        END IF;

        -- total = subtotal - descuento consumos - descuento agencia
        v_total := v_subtotal - v_desc_consumos - v_desc_agencia;

        -- Insertar resultado en CLP redondeado
        INSERT INTO detalle_diario_huespedes (
            id_huesped, nombre, agencia, alojamiento, consumos, tours,
            subtotal_pago, descuento_consumos, descuentos_agencia, total
        ) VALUES (
            v_id_huesped, v_nombre, v_agencia,
            ROUND(v_alojamiento    * p_tipo_cambio),
            ROUND(v_consumos       * p_tipo_cambio),
            ROUND(v_tours          * p_tipo_cambio),
            ROUND(v_subtotal       * p_tipo_cambio),
            ROUND(v_desc_consumos  * p_tipo_cambio),
            ROUND(v_desc_agencia   * p_tipo_cambio),
            ROUND(v_total          * p_tipo_cambio)
        );

    END LOOP;

    COMMIT;
EXCEPTION
    WHEN OTHERS THEN
        ROLLBACK;
        DBMS_OUTPUT.PUT_LINE('ERROR en sp_cobranza_diaria: ' || SQLERRM);
END sp_cobranza_diaria;
/


-- resetear secuencia y ejecutar el proceso con los parametros del enunciado
ALTER SEQUENCE sq_error RESTART START WITH 1;

BEGIN
    sp_cobranza_diaria(
        p_fecha_proceso => TO_DATE('18/08/2021', 'DD/MM/YYYY'),
        p_tipo_cambio   => 915
    );
END;
/

-- visualizamos resultados
SELECT * FROM detalle_diario_huespedes ORDER BY id_huesped;
SELECT * FROM reg_errores ORDER BY id_error;