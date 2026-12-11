package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.security.MessageDigest
import java.time.Duration
import java.util.Base64

@ConfigurationProperties("mailisle.oauth")
data class OAuthProperties(val google: OAuthClient = OAuthClient(), val microsoft: OAuthClient = OAuthClient(),
    val googleTokenProxy: String = "")
data class OAuthClient(val clientId: String = "", val clientSecret: String = "", val redirectUri: String = "")
data class OAuthProvider(val id: String, val name: String, val authorizationUri: String, val tokenUri: String,
    val scopes: List<String>, val requiredScopes: List<String>, val presetId: String, val client: OAuthClient) {
    val configured: Boolean get() = client.clientId.isNotBlank() && client.clientSecret.isNotBlank() && runCatching {
        val u = URI(client.redirectUri)
        !u.host.isNullOrBlank() && (u.scheme == "https" || (u.scheme == "http" && u.host in listOf("127.0.0.1","localhost"))) &&
            u.userInfo == null && u.query == null && u.fragment == null && u.path == "/api/v1/oauth/callback/$id"
    }.getOrDefault(false)
}
@Component
class OAuthProviders(properties: OAuthProperties) {
    private val providers = listOf(
        OAuthProvider("google","Google / Gmail","https://accounts.google.com/o/oauth2/v2/auth","https://oauth2.googleapis.com/token",
            listOf("https://mail.google.com/"),listOf("https://mail.google.com/"),"gmail",properties.google),
        OAuthProvider("microsoft","Microsoft / Outlook","https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
            "https://login.microsoftonline.com/common/oauth2/v2.0/token",
            listOf("offline_access","https://outlook.office.com/IMAP.AccessAsUser.All","https://outlook.office.com/SMTP.Send"),
            listOf("IMAP.AccessAsUser.All","SMTP.Send"),"outlook",properties.microsoft),
    )
    fun get(id: String) = providers.firstOrNull { it.id == id } ?: throw ApiException(400,"不支持此 OAuth 服务商")
    fun views() = providers.map { mapOf("id" to it.id,"name" to it.name,"configured" to it.configured) }
}
internal fun formEncode(values: Map<String,String>) = values.entries.joinToString("&") {
    URLEncoder.encode(it.key,Charsets.UTF_8) + "=" + URLEncoder.encode(it.value,Charsets.UTF_8)
}
data class OAuthTokens(val accessToken: String, val refreshToken: String?, val expiresIn: Long, val scope: String?)
interface OAuthRemote { fun token(provider: OAuthProvider, fields: Map<String,String>): OAuthTokens }
@Component
class ProviderOAuthRemote(private val mapper: ObjectMapper, properties: OAuthProperties = OAuthProperties()) : OAuthRemote {
    private val client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10))
        .proxy(GoogleTokenProxySelector(properties.googleTokenProxy)).followRedirects(HttpClient.Redirect.NEVER).build()
    override fun token(provider: OAuthProvider, fields: Map<String,String>): OAuthTokens {
        try {
            val request = HttpRequest.newBuilder(URI(provider.tokenUri)).timeout(Duration.ofSeconds(20))
                .header("Content-Type","application/x-www-form-urlencoded").header("Accept","application/json")
                .POST(HttpRequest.BodyPublishers.ofString(formEncode(fields + mapOf("client_id" to provider.client.clientId,"client_secret" to provider.client.clientSecret)))).build()
            val response = client.send(request,HttpResponse.BodyHandlers.ofInputStream())
            val bytes = response.body().use { it.readNBytes(65_537) }
            if (bytes.size > 65_536) throw ApiException(502,"授权服务器响应过大")
            if (response.statusCode() !in 200..299) throw ApiException(if (response.statusCode() in 400..499) 422 else 502,"邮箱授权已失效或被拒绝，请重新授权")
            val data = mapper.readTree(bytes)
            val access = data.path("access_token").asText()
            if (access.isBlank() || !data.path("token_type").asText().equals("Bearer",true)) throw ApiException(502,"授权服务器未返回有效访问令牌")
            return OAuthTokens(access,data.path("refresh_token").asText().takeIf { it.isNotBlank() },
                data.path("expires_in").asLong(3600).coerceIn(30,86400),data.path("scope").asText().takeIf { it.isNotBlank() })
        } catch (e: ApiException) { throw e }
        catch (_: Exception) { throw ApiException(502,"暂时无法连接授权服务器，请稍后重试") }
    }
}

/** Separate from the authorization controller so transports can refresh without a dependency cycle. */
@Service
class OAuthTokenStore(private val jdbc: JdbcTemplate, private val vault: SecretVault,
    private val providers: OAuthProviders, private val remote: OAuthRemote) {
    private val locks = Array(64) { Any() }
    fun save(ownerId: String, accountId: String, providerId: String, tokens: OAuthTokens) {
        val refresh = tokens.refreshToken ?: throw ApiException(422,"未获得离线授权，请重新授权并允许持续访问邮箱")
        synchronized(locks[(accountId.hashCode() and Int.MAX_VALUE) % locks.size]) {
            jdbc.update("DELETE FROM oauth_grant WHERE owner_id=? AND account_id=?",ownerId,accountId)
            jdbc.update("INSERT INTO oauth_grant(account_id,owner_id,provider,access_cipher,refresh_cipher,expires_at) VALUES(?,?,?,?,?,?)",
                accountId,ownerId,providerId,vault.encrypt(tokens.accessToken),vault.encrypt(refresh),System.currentTimeMillis()+tokens.expiresIn*1000)
        }
    }
    fun credential(account: StoredAccount): String {
        if (account.credentialOverride || account.view.authType != MailAuthType.OAUTH2) return vault.decrypt(account.encryptedSecret)
        val id = account.view.id
        synchronized(locks[(id.hashCode() and Int.MAX_VALUE) % locks.size]) {
            val grant = jdbc.queryForList("SELECT * FROM oauth_grant WHERE owner_id=? AND account_id=?",account.ownerId,id).firstOrNull()
                ?: return vault.decrypt(account.encryptedSecret) // Explicit manual-token accounts remain supported.
            if ((grant["expires_at"] as Number).toLong() > System.currentTimeMillis()+60_000) return vault.decrypt(grant["access_cipher"] as String)
            val provider = providers.get(grant["provider"] as String)
            if (!provider.configured) throw ApiException(422,"此服务商的 OAuth 配置已停用，请检查后端配置")
            val refresh = vault.decrypt(grant["refresh_cipher"] as String)
            val tokens = remote.token(provider,mapOf("grant_type" to "refresh_token","refresh_token" to refresh))
            checkScopes(provider,tokens)
            jdbc.update("UPDATE oauth_grant SET access_cipher=?,refresh_cipher=?,expires_at=? WHERE owner_id=? AND account_id=?",
                vault.encrypt(tokens.accessToken),vault.encrypt(tokens.refreshToken ?: refresh),System.currentTimeMillis()+tokens.expiresIn*1000,account.ownerId,id)
            return tokens.accessToken
        }
    }
}
internal fun checkScopes(provider: OAuthProvider, tokens: OAuthTokens) {
    val granted = tokens.scope?.split(' ') ?: return // Some providers omit unchanged scopes on refresh.
    if (provider.requiredScopes.any { required -> granted.none { it.equals(required,true) || it.substringAfterLast('/').equals(required,true) } })
        throw ApiException(422,"未授权完整的邮箱收发权限，请重新授权")
}
data class OAuthStartInput(val provider: String, val email: String, val name: String = "", val accountId: String? = null)
data class OAuthStartView(val id: String, val authorizationUrl: String, val expiresAt: Long)
data class OAuthFlowView(val id: String, val status: String, val accountId: String?, val message: String?)

@Service
class OAuthAccountLinker(private val accountService: AccountService, private val tokens: OAuthTokenStore, private val jdbc: JdbcTemplate) {
    @Transactional
    fun link(ownerId: String, input: AccountInput, accountId: String?, providerId: String, result: OAuthTokens, flowId: String) {
        val account = accountService.save(ownerId,input,accountId)
        tokens.save(ownerId,account.id,providerId,result)
        jdbc.update("UPDATE oauth_flow SET flow_status='SUCCEEDED',account_id=?,verifier_cipher='' WHERE id=?",account.id,flowId)
    }
}

@Service
class OAuthService(private val jdbc: JdbcTemplate, private val vault: SecretVault, private val providers: OAuthProviders,
    private val remote: OAuthRemote, private val accounts: AccountRepository, private val linker: OAuthAccountLinker) {
    fun begin(ownerId: String, input: OAuthStartInput): OAuthStartView {
        val provider = providers.get(input.provider)
        if (!provider.configured) throw ApiException(409,"请先在后端配置该服务商的 OAuth 应用及回调地址")
        val email = validAddress(input.email)
        if (input.name.length > 100 || input.name.any { it == '\r' || it == '\n' }) throw ApiException(400,"账户名称无效")
        input.accountId?.let {
            val old = accounts.get(ownerId,it)
            if (!old.view.email.equals(email,true) || old.view.providerId != provider.presetId) throw ApiException(400,"重新授权的邮箱和服务商必须与原账户一致")
        }
        val id = randomToken(); val state = randomToken(); val verifier = randomToken()+randomToken()
        val challenge = Base64.getUrlEncoder().withoutPadding().encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(Charsets.US_ASCII)))
        val expires = System.currentTimeMillis()+600_000
        jdbc.update("DELETE FROM oauth_flow WHERE expires_at < ?",System.currentTimeMillis()-86_400_000)
        jdbc.update("INSERT INTO oauth_flow(id,state_hash,owner_id,provider,email,display_name,account_id,verifier_cipher,flow_status,expires_at) VALUES(?,?,?,?,?,?,?,?,'PENDING',?)",
            id,sha256(state),ownerId,provider.id,email,input.name.ifBlank { email },input.accountId,vault.encrypt(verifier),expires)
        val parameters = mutableMapOf("client_id" to provider.client.clientId,"redirect_uri" to provider.client.redirectUri,
            "response_type" to "code","scope" to provider.scopes.joinToString(" "),"state" to state,
            "code_challenge" to challenge,"code_challenge_method" to "S256","login_hint" to email)
        if (provider.id == "google") {
            parameters["access_type"] = "offline"
            parameters["prompt"] = "select_account consent"
        }
        else parameters["prompt"]="select_account"
        return OAuthStartView(id,provider.authorizationUri+"?"+formEncode(parameters),expires)
    }
    fun status(ownerId: String, id: String): OAuthFlowView {
        val row = jdbc.queryForList("SELECT * FROM oauth_flow WHERE owner_id=? AND id=?",ownerId,id).firstOrNull() ?: throw ApiException(404,"授权流程不存在")
        val status = row["flow_status"] as String
        return OAuthFlowView(id,if (status in listOf("PENDING","PROCESSING") && (row["expires_at"] as Number).toLong() < System.currentTimeMillis()) "EXPIRED" else status,
            row["account_id"] as String?,row["error_message"] as String?)
    }
    fun cancel(ownerId: String, id: String) {
        jdbc.update("UPDATE oauth_flow SET flow_status='CANCELLED' WHERE owner_id=? AND id=? AND flow_status='PENDING'",ownerId,id)
    }
    fun callback(providerId: String, state: String, code: String?, error: String?) {
        if (state.length !in 32..256) throw ApiException(400,"无效的授权状态")
        val row = jdbc.queryForList("SELECT * FROM oauth_flow WHERE state_hash=? AND provider=?",sha256(state),providerId).firstOrNull()
            ?: throw ApiException(400,"无效的授权状态")
        val id = row["id"] as String
        if (jdbc.update("UPDATE oauth_flow SET flow_status='PROCESSING' WHERE id=? AND flow_status='PENDING' AND expires_at>?",id,System.currentTimeMillis()) != 1)
            throw ApiException(409,"授权已处理、已取消或已过期，请返回客户端重新开始")
        try {
            if (error != null || code.isNullOrBlank() || code.length > 8192) throw ApiException(422,"授权未完成，请返回客户端重新授权")
            val provider = providers.get(providerId)
            val result = remote.token(provider,mapOf("grant_type" to "authorization_code","code" to code,
                "redirect_uri" to provider.client.redirectUri,"code_verifier" to vault.decrypt(row["verifier_cipher"] as String)))
            checkScopes(provider,result)
            if (result.refreshToken == null) throw ApiException(422,"未取得离线访问权限，请重新授权")
            val ownerId = row["owner_id"] as String
            val previous = (row["account_id"] as String?)?.let { accounts.get(ownerId,it).view }
            val preset = providerPresets().first { it.id == provider.presetId }
            // IMAP and SMTP authenticate the exact requested mailbox before its configuration is persisted.
            linker.link(ownerId,AccountInput(row["display_name"] as String,row["email"] as String,provider.presetId,
                imap=preset.imap!!,smtp=preset.smtp!!,username=row["email"] as String,authType=MailAuthType.OAUTH2,
                secret=result.accessToken,identities=previous?.identities.orEmpty(),saveSentCopy=previous?.saveSentCopy ?: false),previous?.id,providerId,result,id)
        } catch (e: Exception) {
            jdbc.update("UPDATE oauth_flow SET flow_status='FAILED',error_message=?,verifier_cipher='' WHERE id=?",
                if (e is ApiException) e.message.take(300) else "授权未能完成，请重新尝试",id)
        }
    }
}
