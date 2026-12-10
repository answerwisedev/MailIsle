package ac.answer.mailisle

import jakarta.validation.constraints.Email
import jakarta.validation.constraints.NotBlank
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import java.net.IDN
import java.util.Hashtable
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import javax.naming.directory.InitialDirContext

/** Discovery returns fixed presets only. DNS never supplies a credential destination. */
data class DiscoveryInput(@field:Email @field:NotBlank val email: String)
data class MailboxConfiguration(val provider: ProviderPreset?, val source: String)

fun interface MailMxResolver { fun lookup(domain: String): List<String> }

@Component
class DnsMailMxResolver : MailMxResolver {
    override fun lookup(domain: String): List<String> {
        val environment = Hashtable<String, String>().apply {
            put("java.naming.factory.initial", "com.sun.jndi.dns.DnsContextFactory")
            put("com.sun.jndi.dns.timeout.initial", "1000")
            put("com.sun.jndi.dns.timeout.retries", "1")
        }
        val context = InitialDirContext(environment)
        try {
            val records = context.getAttributes(domain, arrayOf("MX")).get("MX") ?: return emptyList()
            return (0 until records.size()).map { records.get(it).toString().substringAfter(' ').trim().trimEnd('.').lowercase() }
        } finally { context.close() }
    }
}

@Service
class MailboxDiscovery(private val resolver: MailMxResolver) {
    private val pendingMx = ConcurrentHashMap<String,CompletableFuture<MailboxConfiguration>>()

    fun discover(value: String): MailboxConfiguration {
        val address = validAddress(value.trim())
        val domain = runCatching { IDN.toASCII(address.substringAfterLast('@')).lowercase() }
            .getOrElse { throw ApiException(400, "邮箱域名无效") }
        if (!address.contains('@') || domain.length > 253 || !domain.contains('.') ||
            domain.split('.').any { !Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?").matches(it) } ||
            domain.split('.').all { it.all(Char::isDigit) }) throw ApiException(400, "邮箱域名无效")
        val direct = when(domain) {
            "qq.com", "foxmail.com" -> "qq"
            "163.com" -> "163"
            "126.com" -> "126"
            "gmail.com", "googlemail.com" -> "gmail"
            "outlook.com", "hotmail.com", "live.com", "msn.com" -> "outlook"
            "fastmail.com" -> "fastmail"
            "purelymail.com" -> "purelymail"
            else -> null
        }
        if (direct != null) return configuration(direct, "DOMAIN")
        val lookup = CompletableFuture<MailboxConfiguration>()
        pendingMx.putIfAbsent(domain,lookup)?.let { return it.join() }
        try {
            return discoverMx(domain).also(lookup::complete)
        } catch (error: Throwable) {
            lookup.completeExceptionally(error)
            throw error
        } finally {
            pendingMx.remove(domain,lookup)
        }
    }

    private fun discoverMx(domain: String): MailboxConfiguration {
        val hosts = runCatching { resolver.lookup(domain) }.getOrDefault(emptyList())
        // Mixed providers or unrecognised relays cannot determine the mailbox host reliably.
        val providers = hosts.map { providerForMx(it.trim().trimEnd('.').lowercase()) }.distinct()
        return if (providers.size == 1 && providers.single() != null)
            configuration(providers.single()!!, "MX") else MailboxConfiguration(null, "MANUAL")
    }
    private fun providerForMx(host: String): String? = when {
        host in setOf("mxbiz1.qq.com", "mxbiz2.qq.com") -> "tencent_exmail"
        host in setOf("mx1.feishu.cn", "mx2.feishu.cn", "mx3.feishu.cn") -> "feishu"
        host == "mailserver.purelymail.com" -> "purelymail"
        host == "smtp.google.com" || Regex("(?:alt[1-4]\\.)?aspmx\\.l\\.google\\.com").matches(host) -> "gmail"
        host.endsWith(".mail.protection.outlook.com") -> "outlook"
        else -> null
    }
    private fun configuration(id: String, source: String) = MailboxConfiguration(providerPresets().first { it.id == id }, source)
}
