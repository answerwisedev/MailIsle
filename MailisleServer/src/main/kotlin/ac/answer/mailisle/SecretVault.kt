package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.slf4j.LoggerFactory
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.context.event.ApplicationReadyEvent
import org.springframework.context.event.EventListener
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Component
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Duration
import java.util.Base64
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal val secureRandom = SecureRandom()
internal fun randomToken(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also(secureRandom::nextBytes))
internal fun sha256(value: String): String = sha256(value.toByteArray())
internal fun sha256(value: ByteArray): String = java.util.HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(value))

private val keyIdPattern = Regex("^[a-zA-Z0-9._-]{1,32}$")
private const val LOCAL_LEGACY_KEY_ID = "local"

internal fun privateFile(path: Path, initial: () -> ByteArray): ByteArray {
    Files.createDirectories(path.toAbsolutePath().parent)
    if (!Files.exists(path)) {
        try {
            val attrs = if (path.fileSystem.supportedFileAttributeViews().contains("posix"))
                arrayOf(PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------"))) else emptyArray()
            Files.newByteChannel(path, setOf(StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE), *attrs).use {
                val buffer = java.nio.ByteBuffer.wrap(initial())
                while (buffer.hasRemaining()) it.write(buffer)
            }
        } catch (_: java.nio.file.FileAlreadyExistsException) { /* Another starter won the race. */ }
    }
    return Files.readAllBytes(path)
}

/**
 * Pluggable external Key-Encryption-Key (KEK) provider for envelope encryption (`v3` ciphertexts).
 * Implementations wrap and unwrap freshly generated 256-bit Data Encryption Keys (DEKs).
 */
interface EnvelopeKmsProvider {
    val providerId: String
    fun wrapDataKey(rawDek: ByteArray): String
    fun unwrapDataKey(wrappedDek: String): ByteArray
}

/**
 * Zero-dependency HashiCorp Vault / OpenBao Transit Secrets Engine KEK provider.
 * Uses `/v1/<mount>/encrypt/<key>` and `/v1/<mount>/decrypt/<key>` to wrap/unwrap per-secret 256-bit DEKs.
 */
class VaultTransitKmsProvider(
    private val vaultAddr: String,
    private val vaultToken: String,
    private val transitMount: String = "transit",
    private val transitKey: String = "mailisle",
    private val namespace: String = "",
    private val httpClient: HttpClient = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10)).build(),
    private val mapper: ObjectMapper = ObjectMapper(),
) : EnvelopeKmsProvider {
    override val providerId: String = "vault"

    init {
        require(vaultAddr.startsWith("https://") || vaultAddr.startsWith("http://127.0.0.1") || vaultAddr.startsWith("http://localhost")) {
            "mailisle.vault-addr 必须为 https://（本地测试允许 localhost/127.0.0.1）"
        }
        require(vaultToken.isNotBlank()) { "启用 Vault KMS 时必须配置 mailisle.vault-token" }
        require(transitMount.matches(Regex("^[a-zA-Z0-9._/-]{1,64}$"))) { "无效的 Vault transit mount" }
        require(transitKey.matches(Regex("^[a-zA-Z0-9._-]{1,64}$"))) { "无效的 Vault transit key" }
    }

    override fun wrapDataKey(rawDek: ByteArray): String {
        val b64 = Base64.getEncoder().encodeToString(rawDek)
        val body = mapper.writeValueAsString(mapOf("plaintext" to b64))
        val res = postJson("encrypt/$transitKey", body)
        return res.path("data").path("ciphertext").asText("").takeIf { it.isNotBlank() }
            ?: error("Vault Transit 未返回有效的 ciphertext")
    }

    override fun unwrapDataKey(wrappedDek: String): ByteArray {
        val body = mapper.writeValueAsString(mapOf("ciphertext" to wrappedDek))
        val res = postJson("decrypt/$transitKey", body)
        val b64 = res.path("data").path("plaintext").asText("").takeIf { it.isNotBlank() }
            ?: error("Vault Transit 未返回有效的 plaintext")
        val decoded = Base64.getDecoder().decode(b64)
        require(decoded.size == 32) { "Vault Transit 解包后的 DEK 长度异常" }
        return decoded
    }

    private fun postJson(pathSuffix: String, jsonBody: String): com.fasterxml.jackson.databind.JsonNode {
        val base = vaultAddr.trimEnd('/')
        val mount = transitMount.trim('/')
        val builder = HttpRequest.newBuilder(URI.create("$base/v1/$mount/$pathSuffix"))
            .timeout(Duration.ofSeconds(10))
            .header("X-Vault-Token", vaultToken)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(jsonBody, StandardCharsets.UTF_8))
        if (namespace.isNotBlank()) {
            builder.header("X-Vault-Namespace", namespace.trim())
        }
        val response = httpClient.send(builder.build(), HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        if (response.statusCode() !in 200..299) {
            error("Vault Transit 请求失败 (HTTP ${response.statusCode()})")
        }
        return mapper.readTree(response.body())
    }
}

data class KeyRotationSummary(
    val activeProvider: String,
    val activeKeyId: String,
    val rotatedValues: Int,
    val skippedValues: Int,
    val byTable: Map<String, Int>,
)

@Component
class SecretVault private constructor(
    private val properties: MailProperties,
    private val jdbc: JdbcTemplate,
    private val kmsProvider: EnvelopeKmsProvider?,
    private val keys: Map<String, SecretKeySpec>,
    val activeProvider: String,
    val activeKeyId: String,
) {
    private val log = LoggerFactory.getLogger(SecretVault::class.java)

    @Autowired
    constructor(properties: MailProperties, jdbc: JdbcTemplate) : this(properties, jdbc, null)

    constructor(
        properties: MailProperties,
        jdbc: JdbcTemplate,
        kmsProviderOverride: EnvelopeKmsProvider? = null,
    ) : this(
        properties = properties,
        jdbc = jdbc,
        state = initializeState(properties, jdbc, kmsProviderOverride),
    )

    private constructor(properties: MailProperties, jdbc: JdbcTemplate, state: VaultState) : this(
        properties = properties,
        jdbc = jdbc,
        kmsProvider = state.kmsProvider,
        keys = state.keys,
        activeProvider = state.activeProvider,
        activeKeyId = state.activeKeyId,
    )

    private data class VaultState(
        val kmsProvider: EnvelopeKmsProvider?,
        val keys: Map<String, SecretKeySpec>,
        val activeProvider: String,
        val activeKeyId: String,
    )

    companion object {
        private fun parseMasterKeys(raw: String): Map<String, SecretKeySpec> {
            if (raw.isBlank()) return emptyMap()
            val out = linkedMapOf<String, SecretKeySpec>()
            for (token in raw.split(',', ';', '\n')) {
                val entry = token.trim()
                if (entry.isEmpty()) continue
                val sep = entry.indexOf(':')
                require(sep > 0 && sep < entry.length - 1) {
                    "mailisle.master-keys 格式错误，应为 kid:base64_32bytes"
                }
                val kid = entry.substring(0, sep).trim()
                require(keyIdPattern.matches(kid)) { "无效的密钥标识: $kid" }
                val keyBytes = try {
                    Base64.getDecoder().decode(entry.substring(sep + 1).trim())
                } catch (_: IllegalArgumentException) {
                    throw IllegalArgumentException("密钥 $kid 不是有效的 Base64")
                }
                require(keyBytes.size == 32) { "密钥 $kid 解码后必须为 32 字节（256 位）" }
                out[kid] = SecretKeySpec(keyBytes, "AES")
            }
            return out
        }

        private fun initializeState(
            properties: MailProperties,
            jdbc: JdbcTemplate,
            kmsProviderOverride: EnvelopeKmsProvider?,
        ): VaultState {
            val provider = properties.keyProvider.trim().lowercase(Locale.ROOT).ifEmpty { "local-file" }
            val configuredKeys = parseMasterKeys(properties.masterKeys).toMutableMap()
            val localKeyPath = Path.of(properties.dataDirectory, "credentials.key")

            // If a local credentials.key exists on disk, always load it into the keyring
            // as a decryption fallback so zero-downtime migration from local-file -> env/vault works.
            if (Files.exists(localKeyPath)) {
                val bytes = Files.readAllBytes(localKeyPath)
                require(bytes.size == 32) { "credentials.key 必须为 32 字节" }
                configuredKeys.putIfAbsent(LOCAL_LEGACY_KEY_ID, SecretKeySpec(bytes, "AES"))
            }

            return when (provider) {
                "local-file" -> {
                    if (!Files.exists(localKeyPath)) {
                        val hasExistingAccounts = runCatching {
                            jdbc.queryForObject("SELECT COUNT(*) FROM mail_account", Long::class.java) ?: 0L
                        }.getOrDefault(0L) > 0L
                        if (hasExistingAccounts && configuredKeys.isEmpty()) {
                            error("邮箱密钥文件缺失。请恢复与数据库配套的 credentials.key，禁止生成替代密钥。")
                        }
                        val bytes = privateFile(localKeyPath) { ByteArray(32).also(secureRandom::nextBytes) }
                        require(bytes.size == 32) { "credentials.key 必须为 32 字节" }
                        configuredKeys[LOCAL_LEGACY_KEY_ID] = SecretKeySpec(bytes, "AES")
                    }
                    val activeKid = properties.activeKeyId.trim().ifEmpty { LOCAL_LEGACY_KEY_ID }
                    require(activeKid in configuredKeys) { "未找到激活的密钥标识: $activeKid" }
                    VaultState(kmsProviderOverride, configuredKeys, "local-file", activeKid)
                }
                "env" -> {
                    require(configuredKeys.isNotEmpty()) {
                        "启用 env 密钥环模式时必须配置 mailisle.master-keys（格式：kid:base64_32bytes）"
                    }
                    val activeKid = properties.activeKeyId.trim().ifEmpty { configuredKeys.keys.first() }
                    require(activeKid in configuredKeys) {
                        "mailisle.active-key-id ($activeKid) 不在 mailisle.master-keys 密钥环中"
                    }
                    VaultState(kmsProviderOverride, configuredKeys, "env", activeKid)
                }
                "vault" -> {
                    val kms = kmsProviderOverride ?: VaultTransitKmsProvider(
                        vaultAddr = properties.vaultAddr.trim(),
                        vaultToken = properties.vaultToken.trim(),
                        transitMount = properties.vaultTransitMount.trim().ifEmpty { "transit" },
                        transitKey = properties.vaultTransitKey.trim().ifEmpty { "mailisle" },
                        namespace = properties.vaultNamespace.trim(),
                    )
                    VaultState(kms, configuredKeys, kms.providerId, "${kms.providerId}:${properties.vaultTransitKey.trim().ifEmpty { "mailisle" }}")
                }
                else -> error("不支持的 mailisle.key-provider: $provider（支持 local-file、env、vault）")
            }
        }
    }

    @EventListener(ApplicationReadyEvent::class)
    fun onApplicationReady() {
        if (!properties.autoRotateKeysOnStartup) return
        val summary = rotateAllSecrets()
        log.info(
            "Startup secret rotation completed: provider={}, activeKeyId={}, rotated={}, skipped={}",
            summary.activeProvider,
            summary.activeKeyId,
            summary.rotatedValues,
            summary.skippedValues,
        )
    }

    fun loadedKeyIds(): List<String> = keys.keys.sorted()

    fun encrypt(plaintext: String): String {
        val kms = kmsProvider
        if (kms != null && activeProvider == kms.providerId) {
            val dek = ByteArray(32).also(secureRandom::nextBytes)
            val wrappedDek = kms.wrapDataKey(dek)
            val wrappedB64 = Base64.getUrlEncoder().withoutPadding()
                .encodeToString(wrappedDek.toByteArray(StandardCharsets.UTF_8))
            val header = "v3:${kms.providerId}:$wrappedB64"
            val nonce = ByteArray(12).also(secureRandom::nextBytes)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(dek, "AES"), GCMParameterSpec(128, nonce))
            cipher.updateAAD(header.toByteArray(StandardCharsets.UTF_8))
            val encrypted = cipher.doFinal(plaintext.toByteArray(StandardCharsets.UTF_8))
            return "$header:${Base64.getEncoder().encodeToString(nonce + encrypted)}"
        }

        val key = keys[activeKeyId] ?: error("缺少激活密钥: $activeKeyId")
        val header = "v2:$activeKeyId"
        val nonce = ByteArray(12).also(secureRandom::nextBytes)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(header.toByteArray(StandardCharsets.UTF_8))
        val encrypted = cipher.doFinal(plaintext.toByteArray(StandardCharsets.UTF_8))
        return "$header:${Base64.getEncoder().encodeToString(nonce + encrypted)}"
    }

    fun decrypt(encoded: String): String {
        if (encoded.startsWith("v3:")) {
            val parts = encoded.split(':')
            require(parts.size == 4) { "密文信封格式无效 (v3)" }
            val providerId = parts[1]
            val wrappedB64 = parts[2]
            val payloadB64 = parts[3]
            val kms = kmsProvider
            require(kms != null && kms.providerId == providerId) {
                "缺少用于解密密文的外部 KMS 提供方: $providerId"
            }
            val wrappedDek = String(Base64.getUrlDecoder().decode(wrappedB64), StandardCharsets.UTF_8)
            val dek = kms.unwrapDataKey(wrappedDek)
            val bytes = Base64.getDecoder().decode(payloadB64)
            val header = "v3:$providerId:$wrappedB64"
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(dek, "AES"), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
            cipher.updateAAD(header.toByteArray(StandardCharsets.UTF_8))
            return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), StandardCharsets.UTF_8)
        }

        if (encoded.startsWith("v2:")) {
            val firstColon = encoded.indexOf(':')
            val secondColon = encoded.indexOf(':', firstColon + 1)
            require(secondColon > firstColon + 1) { "密文版本格式无效 (v2)" }
            val kid = encoded.substring(firstColon + 1, secondColon)
            val key = keys[kid] ?: error("未加载解密所需的密钥标识: $kid")
            val payloadB64 = encoded.substring(secondColon + 1)
            val bytes = Base64.getDecoder().decode(payloadB64)
            val header = "v2:$kid"
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
            cipher.updateAAD(header.toByteArray(StandardCharsets.UTF_8))
            return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), StandardCharsets.UTF_8)
        }

        // Legacy v1 format: raw base64(nonce[12] || ciphertext || tag[16]) using the local key.
        val legacyKey = keys[LOCAL_LEGACY_KEY_ID] ?: keys.values.firstOrNull()
            ?: error("缺少用于解密历史密文的密钥")
        val bytes = Base64.getDecoder().decode(encoded)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, legacyKey, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), StandardCharsets.UTF_8)
    }

    /** Returns true if [encoded] was encrypted under a legacy format or a non-active key/provider. */
    fun needsRotation(encoded: String?): Boolean {
        if (encoded.isNullOrBlank()) return false
        val kms = kmsProvider
        if (kms != null && activeProvider == kms.providerId) {
            return !encoded.startsWith("v3:${kms.providerId}:")
        }
        return !encoded.startsWith("v2:$activeKeyId:")
    }

    fun inspectFormatTag(encoded: String?): String {
        if (encoded.isNullOrBlank()) return "empty"
        if (encoded.startsWith("v3:")) {
            val parts = encoded.split(':')
            return if (parts.size >= 2) "v3:${parts[1]}" else "v3:invalid"
        }
        if (encoded.startsWith("v2:")) {
            val parts = encoded.split(':')
            return if (parts.size >= 2) "v2:${parts[1]}" else "v2:invalid"
        }
        return "v1:legacy"
    }

    private data class EncryptedTarget(val table: String, val pkColumn: String, val columns: List<String>)

    private val encryptedTargets = listOf(
        EncryptedTarget("mail_account", "id", listOf("secret_cipher")),
        EncryptedTarget("oauth_grant", "account_id", listOf("access_cipher", "refresh_cipher")),
        EncryptedTarget("oauth_flow", "id", listOf("verifier_cipher")),
        EncryptedTarget("social_auth_flow", "id", listOf("verifier_cipher", "auth_json_cipher")),
        EncryptedTarget("mobile_push_device", "id", listOf("token_cipher")),
        EncryptedTarget("push_webhook", "id", listOf("url_cipher", "token_cipher")),
    )

    fun statusSummary(): Map<String, Any> {
        val formatCounts = linkedMapOf<String, Int>()
        var pendingRotation = 0
        for (target in encryptedTargets) {
            val cols = (listOf(target.pkColumn) + target.columns).joinToString(",")
            val rows = runCatching {
                jdbc.queryForList("SELECT $cols FROM ${target.table}")
            }.getOrDefault(emptyList())
            for (row in rows) {
                for (col in target.columns) {
                    val value = row[col] as? String ?: row[col.uppercase(Locale.ROOT)] as? String
                    if (value.isNullOrBlank()) continue
                    val tag = inspectFormatTag(value)
                    formatCounts[tag] = (formatCounts[tag] ?: 0) + 1
                    if (needsRotation(value)) pendingRotation++
                }
            }
        }
        return mapOf(
            "activeProvider" to activeProvider,
            "activeKeyId" to activeKeyId,
            "loadedKeyIds" to loadedKeyIds(),
            "pendingRotationValues" to pendingRotation,
            "ciphertextFormats" to formatCounts,
        )
    }

    /**
     * Re-encrypts all persisted secrets across all tables that are not yet encrypted under the active
     * key/provider. Safe to run repeatedly (idempotent) and never logs plaintext or key material.
     */
    fun rotateAllSecrets(): KeyRotationSummary {
        var rotatedTotal = 0
        var skippedTotal = 0
        val byTable = linkedMapOf<String, Int>()
        for (target in encryptedTargets) {
            val cols = (listOf(target.pkColumn) + target.columns).joinToString(",")
            val rows = runCatching {
                jdbc.queryForList("SELECT $cols FROM ${target.table}")
            }.getOrDefault(emptyList())
            var tableRotated = 0
            for (row in rows) {
                val pk = (row[target.pkColumn] ?: row[target.pkColumn.uppercase(Locale.ROOT)])?.toString() ?: continue
                for (col in target.columns) {
                    val current = row[col] as? String ?: row[col.uppercase(Locale.ROOT)] as? String
                    if (current.isNullOrBlank()) continue
                    if (!needsRotation(current)) {
                        skippedTotal++
                        continue
                    }
                    val plaintext = decrypt(current)
                    val reencrypted = encrypt(plaintext)
                    jdbc.update("UPDATE ${target.table} SET $col=? WHERE ${target.pkColumn}=?", reencrypted, pk)
                    rotatedTotal++
                    tableRotated++
                }
            }
            if (tableRotated > 0) byTable[target.table] = tableRotated
        }
        return KeyRotationSummary(
            activeProvider = activeProvider,
            activeKeyId = activeKeyId,
            rotatedValues = rotatedTotal,
            skippedValues = skippedTotal,
            byTable = byTable,
        )
    }
}
