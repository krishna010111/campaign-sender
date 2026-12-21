package dev.shop;

import org.junit.jupiter.api.Test;

import java.sql.SQLTransientConnectionException;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class FlagsTest {

    @Test
    void defaultsAreTheFixedValues() {
        Flags f = Flags.defaults();
        assertTrue(f.localCache());
        assertTrue(f.singleFlight());
        assertFalse(f.inventoryLock());
        assertFalse(f.ordersNPlusOne());
        assertEquals(8, f.dbPoolSize());
    }

    @Test
    void overridesUnknownKeysIgnoredAndBadNumbersFallBack() {
        Flags f = Flags.merge(Map.of("inventoryMode", "lock", "dbPoolSize", "abc", "nope", "x", "dbConnTimeoutMs", "10"));
        assertTrue(f.inventoryLock());
        assertEquals(8, f.dbPoolSize());
        assertEquals(250, f.dbConnTimeoutMs()); // clamped to Hikari's minimum
        assertFalse(f.values().containsKey("nope"));
    }

    @Test
    void classifiesHikariTimeout() {
        var e = new org.springframework.jdbc.CannotGetJdbcConnectionException("x",
                new SQLTransientConnectionException("shop - Connection is not available, request timed out after 1000ms."));
        assertEquals("db_pool", ErrorAdvice.classify(e));
    }

    @Test
    void classifiesTooManyClients() {
        var e = new org.springframework.jdbc.CannotGetJdbcConnectionException("x",
                new java.sql.SQLException("FATAL: sorry, too many clients already"));
        assertEquals("db_conn_limit", ErrorAdvice.classify(e));
    }
}
