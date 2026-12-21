package dev.shop;

import com.zaxxer.hikari.HikariDataSource;
import jakarta.annotation.PostConstruct;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;

import javax.sql.DataSource;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.function.Consumer;

/** Reads shop:flags from Redis every 2 s and applies changes (including resizing the DB pool). */
@Service
public class FlagsService {

    private static final Logger log = LoggerFactory.getLogger(FlagsService.class);

    private final StringRedisTemplate redis;
    private final DataSource dataSource;
    private final String key;
    private final List<Consumer<Flags>> listeners = new ArrayList<>();
    private volatile Flags current = Flags.defaults();

    public FlagsService(StringRedisTemplate redis, DataSource dataSource,
                        @Value("${shop.flags-key}") String key) {
        this.redis = redis;
        this.dataSource = dataSource;
        this.key = key;
    }

    public Flags current() { return current; }

    public void onChange(Consumer<Flags> listener) { listeners.add(listener); }

    @PostConstruct
    void init() { refresh(); }

    @Scheduled(fixedDelay = 2000, initialDelay = 2000)
    public void refresh() {
        Map<String, String> raw = new HashMap<>();
        try {
            redis.<String, String>opsForHash().entries(key).forEach((k, v) -> raw.put(k.toString(), v.toString()));
        } catch (RuntimeException e) {
            // Redis down or overloaded: keep the last flags we know.
            log.debug("cannot read flags: {}", e.toString());
            return;
        }
        Flags next = Flags.merge(raw);
        if (Objects.equals(next.values(), current.values())) return;
        Flags prev = current;
        current = next;
        log.info("flags changed: {}", diff(prev, next));
        applyPool(next);
        listeners.forEach(l -> l.accept(next));
    }

    public void put(Map<String, String> changes) {
        redis.opsForHash().putAll(key, changes);
        refresh();
    }

    private void applyPool(Flags f) {
        if (!(dataSource instanceof HikariDataSource ds)) return;
        int size = f.dbPoolSize();
        if (ds.isRunning()) {
            var mx = ds.getHikariConfigMXBean();
            // Order matters when shrinking: minimumIdle must never exceed maximumPoolSize.
            if (size < mx.getMaximumPoolSize()) { mx.setMinimumIdle(size); mx.setMaximumPoolSize(size); }
            else { mx.setMaximumPoolSize(size); mx.setMinimumIdle(size); }
            mx.setConnectionTimeout(f.dbConnTimeoutMs());
        } else {
            ds.setMaximumPoolSize(size);
            ds.setMinimumIdle(size);
            ds.setConnectionTimeout(f.dbConnTimeoutMs());
        }
    }

    private static String diff(Flags a, Flags b) {
        StringBuilder sb = new StringBuilder();
        b.values().forEach((k, v) -> {
            String old = a.values().get(k);
            if (!Objects.equals(old, v)) sb.append(k).append(' ').append(old).append(" -> ").append(v).append("; ");
        });
        return sb.toString();
    }
}
