package ac.answer.mailisle

import org.springframework.boot.autoconfigure.SpringBootApplication
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.boot.context.properties.EnableConfigurationProperties
import org.springframework.boot.runApplication
import org.springframework.scheduling.annotation.EnableScheduling

@SpringBootApplication
@EnableScheduling
@EnableConfigurationProperties(MailProperties::class, OAuthProperties::class, SocialAuthProperties::class, TranslateProperties::class, AiProperties::class)
class MailApplication

fun main(args: Array<String>) { runApplication<MailApplication>(*args) }

@ConfigurationProperties("mailisle")
data class MailProperties(
    val backgroundSyncSeconds: Long = 60,
    val bodyPrewarmCount: Int = 20,
    val dataDirectory: String = "./data",
    val sessionHours: Long = 0,
    val corsOrigins: List<String> = listOf("http://localhost:7357"),
    val connectionTimeoutMs: Int = 10_000,
    val gmailMailProxy: String = "",
    val gmailProxyInboxPollMs: Int = 5_000,
    val maxAttachmentBytes: Int = 10 * 1024 * 1024,
    val allowedMailHosts: List<String> = emptyList(),
    val allowedJmapHosts: List<String> = emptyList(),
    val allowPrivateMailHosts: Boolean = false,
    val allowInsecureMail: Boolean = false,
    val allowRegistration: Boolean = false,
    val demoUsername: String = "",
    val glamaClaimToken: String = "",
    val openaiAppsChallenge: String = "",
    val publicWebUrl: String = "",
    val maxAccountsPerOwner: Int = 20,
    val maxCachedMessagesPerOwner: Int = 25_000,
    val metricsToken: String = "",
    val keyProvider: String = "local-file",
    val activeKeyId: String = "local",
    val masterKeys: String = "",
    val vaultAddr: String = "",
    val vaultToken: String = "",
    val vaultNamespace: String = "",
    val vaultTransitMount: String = "transit",
    val vaultTransitKey: String = "mailisle",
    val autoRotateKeysOnStartup: Boolean = false,
)
