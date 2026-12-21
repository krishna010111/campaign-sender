package dev.shop;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Load shedding (scenario 7 fix). When more than maxInFlight requests are already being served,
 * answer 503 + Retry-After immediately instead of queueing. A fast "no" costs microseconds; a request
 * that waits 2 s, times out at the client and is then retried costs the server twice.
 *
 * maxInFlight = 0 turns it off (the naive setting).
 */
@Component
public class LoadShedFilter extends OncePerRequestFilter {

    private final FlagsService flags;
    private final AtomicInteger inFlight = new AtomicInteger();
    private final Counter shed;

    public LoadShedFilter(FlagsService flags, MeterRegistry meters) {
        this.flags = flags;
        Gauge.builder("shop_inflight_requests", inFlight, AtomicInteger::get).register(meters);
        this.shed = Counter.builder("shop_shed_total").register(meters);
    }

    @Override
    protected boolean shouldNotFilter(HttpServletRequest request) {
        return !request.getRequestURI().startsWith("/api/");
    }

    @Override
    protected void doFilterInternal(HttpServletRequest req, HttpServletResponse res, FilterChain chain)
            throws ServletException, IOException {
        int now = inFlight.incrementAndGet();
        try {
            int max = flags.current().maxInFlight();
            if (max > 0 && now > max) {
                shed.increment();
                res.setStatus(503);
                res.setHeader("Retry-After", "1");
                res.setHeader("X-Error", "shed");
                return;
            }
            chain.doFilter(req, res);
        } finally {
            inFlight.decrementAndGet();
        }
    }
}
