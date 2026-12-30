package ac.answer.mailisle

import com.fasterxml.jackson.core.type.TypeReference
import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.mail.internet.InternetAddress
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Repository
import org.springframework.stereotype.Service
import java.net.IDN
import java.net.InetAddress
import java.sql.ResultSet
import java.util.UUID

@Repository
@org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
class AccountRepository(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper) {
    private val viewColumns = """id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,
        smtp_host,smtp_port,smtp_security,username,auth_type,identities_json,updated_at,save_sent_copy,jmap_url"""
    init {
        // Metadata-based additive migration works on both H2 and MySQL. Existing accounts are untouched.
        val hasJmap = jdbc.execute(org.springframework.jdbc.core.ConnectionCallback { connection ->
            connection.prepareStatement("SELECT * FROM mail_account WHERE 1=0").use { statement ->
                statement.executeQuery().use { result ->
                    (1..result.metaData.columnCount).any { result.metaData.getColumnName(it).equals("jmap_url", true) }
                }
            }
        }) == true
        if (!hasJmap) jdbc.execute("ALTER TABLE mail_account ADD COLUMN jmap_url VARCHAR(2048)")
    }
    private fun view(rs: ResultSet): AccountView {
        val email = rs.getString("email")
        val ids = identities(rs)
        val primarySignature = ids.firstOrNull { it.email.equals(email, true) }?.signature ?: ""
        return AccountView(
            rs.getString("id"), rs.getString("name"), email, rs.getString("provider_id"),
            MailProtocol.valueOf(rs.getString("protocol")),
            Endpoint(rs.getString("imap_host"), rs.getInt("imap_port"), TransportSecurity.valueOf(rs.getString("imap_security"))),
            Endpoint(rs.getString("smtp_host"), rs.getInt("smtp_port"), TransportSecurity.valueOf(rs.getString("smtp_security"))),
            rs.getString("username"), MailAuthType.valueOf(rs.getString("auth_type")),
            ids,
            true, rs.getLong("updated_at"), rs.getBoolean("save_sent_copy"), rs.getString("jmap_url"), primarySignature,
        )
    }

    private fun identities(rs: ResultSet): List<Identity> =
        mapper.readValue(rs.getString("identities_json"), object : TypeReference<List<Identity>>() {})

    fun owners(): List<String> = jdbc.query("SELECT DISTINCT owner_id FROM mail_account",{ rs,_ -> rs.getString(1) })

    fun list(ownerId: String): List<AccountView> = jdbc.query(
        "SELECT $viewColumns FROM mail_account WHERE owner_id=? ORDER BY created_at,id", { rs,_ -> view(rs) },ownerId)
    fun addresses(ownerId: String): List<String> =
        jdbc.query("SELECT email,identities_json FROM mail_account WHERE owner_id=?",
            { rs,_ -> identities(rs).map(Identity::email) + rs.getString("email") },ownerId).flatten()
    fun name(ownerId: String, id: String): String = jdbc.query(
        "SELECT name FROM mail_account WHERE owner_id=? AND id=?", { rs,_ -> rs.getString(1) },ownerId,id)
        .firstOrNull() ?: throw ApiException(404, "邮箱账户不存在")
    fun get(ownerId: String, id: String): StoredAccount = jdbc.query("SELECT * FROM mail_account WHERE owner_id=? AND id=?",
        { rs,_ -> StoredAccount(rs.getString("owner_id"),view(rs),rs.getString("secret_cipher")) },ownerId,id)
        .firstOrNull() ?: throw ApiException(404, "邮箱账户不存在")
    fun requireOwned(ownerId: String, id: String) {
        val exists = jdbc.queryForObject("SELECT EXISTS(SELECT 1 FROM mail_account WHERE owner_id=? AND id=?)",
            Boolean::class.java,ownerId,id)
        if (exists != true) throw ApiException(404, "邮箱账户不存在")
    }
    fun save(account: StoredAccount, updating: Boolean) {
        val v = account.view
        try {
            if (updating) jdbc.update("""UPDATE mail_account SET name=?,email=?,provider_id=?,protocol=?,imap_host=?,imap_port=?,imap_security=?,
                smtp_host=?,smtp_port=?,smtp_security=?,username=?,auth_type=?,secret_cipher=?,identities_json=?,save_sent_copy=?,updated_at=?,jmap_url=? WHERE owner_id=? AND id=?""",
                v.name,v.email,v.providerId,v.protocol.name,v.imap.host,v.imap.port,v.imap.security.name,
                v.smtp.host,v.smtp.port,v.smtp.security.name,v.username,v.authType.name,account.encryptedSecret,
                mapper.writeValueAsString(v.identities),v.saveSentCopy,v.updatedAt,v.jmapUrl,account.ownerId,v.id)
            else jdbc.update("""INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,
                smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,save_sent_copy,created_at,updated_at,jmap_url)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                v.id,account.ownerId,v.name,v.email,v.providerId,v.protocol.name,v.imap.host,v.imap.port,v.imap.security.name,
                v.smtp.host,v.smtp.port,v.smtp.security.name,v.username,v.authType.name,account.encryptedSecret,
                mapper.writeValueAsString(v.identities),v.saveSentCopy,v.updatedAt,v.updatedAt,v.jmapUrl)
        } catch (_: org.springframework.dao.DuplicateKeyException) { throw ApiException(409, "该邮箱已经添加") }
    }
    @org.springframework.transaction.annotation.Transactional
    fun delete(ownerId: String, id: String) {
        if (jdbc.update("DELETE FROM mail_account WHERE owner_id=? AND id=?", ownerId, id) == 0) throw ApiException(404, "邮箱账户不存在")
        jdbc.update("DELETE FROM oauth_grant WHERE owner_id=? AND account_id=?",ownerId,id)
        for (table in listOf("mail_message_label","mail_message_triage")) {
            jdbc.update("""DELETE FROM $table WHERE owner_id=? AND (
                message_key IN (SELECT id FROM mail_cache WHERE owner_id=? AND account_id=?) OR
                message_key IN (SELECT locator_id FROM mail_membership WHERE owner_id=? AND account_id=?))""",
                ownerId,ownerId,id,ownerId,id)
        }
        jdbc.update("DELETE FROM mail_cache WHERE owner_id=? AND account_id=?",ownerId,id)
    }
    fun clearGrant(ownerId: String, id: String) { jdbc.update("DELETE FROM oauth_grant WHERE owner_id=? AND account_id=?",ownerId,id) }
}

@Service
class EndpointPolicy(private val properties: MailProperties) {
    fun jmapUrl(value: String): java.net.URI {
        val uri = runCatching { java.net.URI(value.trim()) }.getOrElse { throw ApiException(400,"JMAP 地址无效") }
        if (value.length > 2048 || uri.host == null || uri.userInfo != null || uri.fragment != null || uri.query != null ||
            (uri.scheme != "https" && !(uri.scheme == "http" && properties.allowInsecureMail)))
            throw ApiException(400,"请填写不含账号、查询参数的 HTTPS JMAP 会话地址")
        check(Endpoint(uri.host, if (uri.port == -1) (if (uri.scheme == "https") 443 else 80) else uri.port,
            if (uri.scheme == "https") TransportSecurity.TLS else TransportSecurity.NONE), properties.allowedJmapHosts,"allowed-jmap-hosts")
        return uri
    }
    fun normalize(endpoint: Endpoint): Endpoint {
        val host = runCatching { IDN.toASCII(endpoint.host.trim().removeSuffix(".")).lowercase() }
            .getOrElse { throw ApiException(400, "邮件服务器地址无效") }
        if (host.isBlank() || host.length > 253 || !Regex("[a-z0-9.-]+").matches(host)) throw ApiException(400, "请填写邮件服务器主机名，不包含协议或路径")
        if (endpoint.port !in 1..65535) throw ApiException(400, "端口应在 1–65535 之间")
        if (endpoint.security == TransportSecurity.NONE && !properties.allowInsecureMail) throw ApiException(400, "邮件连接必须使用 TLS 或 STARTTLS")
        return endpoint.copy(host = host)
    }
    fun check(endpoint: Endpoint, allowedHosts: List<String> = properties.allowedMailHosts, setting: String = "allowed-mail-hosts") {
        val normalized = normalize(endpoint)
        val allowAll = allowedHosts.any { it.trim() == "*" }
        if (!allowAll && normalized.host !in allowedHosts.map { it.trim().lowercase() })
            throw ApiException(400, "该主机尚未允许连接，请在后端 $setting 配置中加入它")
        if (!properties.allowPrivateMailHosts) {
            val addresses = try { InetAddress.getAllByName(normalized.host) } catch (_: Exception) { throw ApiException(400, "无法解析邮件服务器地址") }
            if (addresses.any(::unsafeMailAddress))
                throw ApiException(400, "默认不连接内网邮件服务器；私有部署需显式启用该选项")
        }
    }
}

internal fun validAddress(value: String): String {
    if (value.length > 254 || value.any { it == '\r' || it == '\n' }) throw ApiException(400, "邮箱地址无效")
    return try {
        InternetAddress(value.trim(), true).also { it.validate(); if (it.personal != null) throw IllegalArgumentException() }.address
    } catch (_: Exception) { throw ApiException(400, "邮箱地址无效") }
}

@Service
class AccountService(private val repository: AccountRepository, private val vault: SecretVault,
    private val policy: EndpointPolicy, private val gateways: GatewayRegistry, private val mailboxLocks: MailboxLocks = MailboxLocks(),
    private val changes: ChangeFeed? = null,
    private val properties: MailProperties = MailProperties()) {
    // Other devices re-read their account list when the change feed moves.
    fun save(ownerId: String, input: AccountInput, id: String? = null): AccountView =
        mailboxLocks.withAccount(id ?: "owner:$ownerId") { saveLocked(ownerId,input,id) }.also { changes?.bump(ownerId) }
    fun delete(ownerId: String, id: String) {
        mailboxLocks.withAccount(id) { repository.delete(ownerId,id) }
        changes?.bump(ownerId)
    }
    private fun saveLocked(ownerId: String, input: AccountInput, id: String?): AccountView {
        val previous = id?.let { repository.get(ownerId, it) }
        if (previous == null && properties.maxAccountsPerOwner > 0) {
            val existingCount = repository.list(ownerId).size
            if (existingCount >= properties.maxAccountsPerOwner) {
                throw ApiException(400, "每个账户最多绑定 ${properties.maxAccountsPerOwner} 个邮箱")
            }
        }
        val email = validAddress(input.email)
        val primarySignature = input.signature.trim()
        if (primarySignature.length > 2000) throw ApiException(400, "邮件签名不能超过 2000 字")
        val identities = (listOf(Identity(email, input.name.trim(), primarySignature)) + input.identities.map {
            if (it.name.length > 100 || it.name.contains('\r') || it.name.contains('\n')) throw ApiException(400, "发信身份名称无效")
            val sig = it.signature.trim()
            if (sig.length > 2000) throw ApiException(400, "邮件签名不能超过 2000 字")
            Identity(validAddress(it.email), it.name.trim(), sig)
        }).distinctBy { it.email.lowercase() }
        if (identities.size > 30) throw ApiException(400, "每个账户最多配置 30 个发信身份")
        if (input.name.isBlank() || input.name.contains('\n') || input.name.contains('\r')) throw ApiException(400, "账户名称无效")
        if (input.username.contains('\r') || input.username.contains('\n')) throw ApiException(400, "登录名无效")
        val jmapUrl = if (input.protocol == MailProtocol.JMAP)
            policy.jmapUrl(input.jmapUrl ?: throw ApiException(400,"请填写 JMAP 会话地址")).toString() else null
        val imap = if (jmapUrl == null) policy.normalize(input.imap) else Endpoint("",993)
        val smtp = if (jmapUrl == null) policy.normalize(input.smtp) else Endpoint("",465)
        if (jmapUrl == null) { policy.check(imap); policy.check(smtp) }
        val secret = input.secret?.takeIf { it.isNotBlank() }
        if (secret != null && secret.length > 16_384) throw ApiException(400, "授权凭据过长")
        if (secret == null && (previous == null || previous.view.protocol != input.protocol || previous.view.jmapUrl != jmapUrl || previous.view.authType != input.authType || previous.view.username != input.username.trim() || previous.view.imap != imap || previous.view.smtp != smtp))
            throw ApiException(400, "首次添加或修改连接信息时，请重新填写密码、授权码或访问令牌")
        val view = AccountView(id ?: UUID.randomUUID().toString(), input.name.trim(), email,
            input.providerId.take(40), input.protocol, imap, smtp, input.username.trim(), input.authType, identities, true, System.currentTimeMillis(), jmapUrl == null && input.saveSentCopy, jmapUrl, primarySignature)
        val account = StoredAccount(ownerId, view, secret?.let(vault::encrypt) ?: previous!!.encryptedSecret, secret != null)
        val gateway = gateways.forAccount(account)
        if (input.verifyConnection) gateway.check(account)
        repository.save(account, id != null)
        if (secret != null || input.authType != MailAuthType.OAUTH2) repository.clearGrant(ownerId,view.id)
        return view
    }
}

fun providerPresets(): List<ProviderPreset> = listOf(
    ProviderPreset("qq", "QQ 邮箱", Endpoint("imap.qq.com",993), Endpoint("smtp.qq.com",465), "先在邮箱设置中开启 IMAP，并使用授权码"),
    ProviderPreset("tencent_exmail", "腾讯企业邮箱 / 企业微信邮箱", Endpoint("imap.exmail.qq.com",993), Endpoint("smtp.exmail.qq.com",465), "使用完整的企业邮箱地址和客户端授权码；需在企业邮箱中开启客户端收发权限"),
    ProviderPreset("feishu", "飞书邮箱", Endpoint("imap.feishu.cn",993), Endpoint("smtp.feishu.cn",465), "公共邮箱使用飞书管理后台的 IMAP/SMTP 密码；成员邮箱使用飞书生成的第三方客户端专用密码"),
    ProviderPreset("purelymail", "Purelymail", Endpoint("imap.purelymail.com",993), Endpoint("smtp.purelymail.com",465), "使用完整邮箱地址登录；启用双重验证后，请填写允许 IMAP 和 SMTP 的应用专用密码"),
    ProviderPreset("163", "网易 163", Endpoint("imap.163.com",993), Endpoint("smtp.163.com",465), "开启 IMAP/SMTP 后使用客户端授权码"),
    ProviderPreset("126", "网易 126", Endpoint("imap.126.com",993), Endpoint("smtp.126.com",465), "开启 IMAP/SMTP 后使用客户端授权码"),
    ProviderPreset("gmail", "Gmail", Endpoint("imap.gmail.com",993), Endpoint("smtp.gmail.com",465), "推荐使用上方浏览器安全授权；也支持适用账号的应用专用密码。OAuth 应用需由后端配置"),
    ProviderPreset("outlook", "Outlook / Microsoft 365", Endpoint("outlook.office365.com",993), Endpoint("smtp.office365.com",587,TransportSecurity.STARTTLS), "请使用上方浏览器安全授权；OAuth 应用需由后端配置，SMTP AUTH 仍受租户策略限制"),
    ProviderPreset("fastmail", "Fastmail", Endpoint("imap.fastmail.com",993), Endpoint("smtp.fastmail.com",465), "使用允许邮件访问的应用专用密码"),
    ProviderPreset("fastmail_jmap", "Fastmail · JMAP", null, null, "使用具有邮件读取及发送权限的 API 令牌", MailProtocol.JMAP, "https://api.fastmail.com/jmap/session"),
    ProviderPreset("jmap", "JMAP / Stalwart", null, null, "填写 HTTPS JMAP 会话地址；服务器主机需加入后端允许列表", MailProtocol.JMAP),
    ProviderPreset("self_hosted", "自建服务器", null,null,"填写 Stalwart / mailcow 等服务器的 IMAP/SMTP 地址，并加入后端主机允许列表"),
    ProviderPreset("custom", "其他邮箱", null,null,"填写服务商提供的连接信息，并确认后端允许连接这些主机"),
)
