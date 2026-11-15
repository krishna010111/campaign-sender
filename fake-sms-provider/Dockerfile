# Build the jar first: mvn -B package   (from the repo root)
FROM eclipse-temurin:21-jre
WORKDIR /app
COPY target/fake-sms-provider.jar app.jar
# Size the heap from the container memory limit, not from the host's RAM.
ENV JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=70"
# Run as a non-root user.
USER 10001
# Exec form: java is PID 1 and receives SIGTERM directly. The shell form
# (ENTRYPOINT java -jar app.jar) runs under /bin/sh, which does not forward
# SIGTERM, so graceful shutdown would never run.
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
