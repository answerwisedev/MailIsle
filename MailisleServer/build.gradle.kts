import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("org.springframework.boot") version "3.5.16"
    id("io.spring.dependency-management") version "1.1.7"
    kotlin("jvm") version "2.2.21"
    kotlin("plugin.spring") version "2.2.21"
}

group = "ac.answer.mailisle"
version = "0.1.0-SNAPSHOT"

java { sourceCompatibility = JavaVersion.VERSION_17 }
kotlin { compilerOptions { jvmTarget.set(JvmTarget.JVM_17); freeCompilerArgs.add("-Xjsr305=strict") } }
repositories { mavenCentral() }

dependencies {
    implementation("org.springframework.boot:spring-boot-starter-web")
    implementation("org.springframework.boot:spring-boot-starter-jdbc")
    implementation("org.springframework.boot:spring-boot-starter-validation")
    implementation("org.springframework.security:spring-security-crypto")
    implementation("com.fasterxml.jackson.module:jackson-module-kotlin")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
    implementation("org.eclipse.angus:jakarta.mail:2.0.5")
    implementation("org.jsoup:jsoup:1.21.2")
    runtimeOnly("com.h2database:h2")
    runtimeOnly("com.mysql:mysql-connector-j")
    testImplementation("org.springframework.boot:spring-boot-starter-test")
    testImplementation("com.icegreen:greenmail:2.1.5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")
}

tasks.withType<Test> { useJUnitPlatform() }
tasks.jar { enabled = false }

// Isolated, opt-in disk and cross-client workloads. Keep normal unit tests lightweight.
if (providers.gradleProperty("mailStress").isPresent) {
    kotlin.sourceSets.test { kotlin.srcDir("src/stress/kotlin") }
    tasks.test {
        maxHeapSize = "2g"
        systemProperty("mailRows", providers.gradleProperty("mailRows").getOrElse("10000"))
        outputs.upToDateWhen { false }
        testLogging.showStandardStreams = true
    }
}
