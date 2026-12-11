FROM gradle:8.14.3-jdk17 AS build
WORKDIR /source
COPY build.gradle.kts settings.gradle.kts ./
COPY src ./src
RUN gradle --no-daemon bootJar

FROM eclipse-temurin:17-jre
RUN useradd --system --uid 10001 --create-home mailisle
WORKDIR /app
COPY --from=build /source/build/libs/MailisleServer-*.jar /app/mailisle.jar
RUN mkdir -p /app/data /app/config && chown -R mailisle:mailisle /app
USER mailisle
EXPOSE 8086
VOLUME ["/app/data", "/app/config"]
ENTRYPOINT ["java", "-jar", "/app/mailisle.jar", "--server.address=0.0.0.0"]
