package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import com.fasterxml.jackson.databind.node.NullNode
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.http.MediaType
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.*
import java.nio.file.Files

@SpringBootTest
@AutoConfigureMockMvc
class PublicAuthAndAccountDeletionTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-public-auth-")

        @JvmStatic
        @DynamicPropertySource
        fun props(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { dataDir.toAbsolutePath().toString() }
            registry.add("mailisle.allow-registration") { "true" }
        }
    }

    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper

    @Test
    fun `public registration, multi-user isolation, and self-service account deletion work end-to-end`() {
        val statusRes = mvc.perform(get("/api/v1/system/status"))
            .andExpect(status().isOk)
            .andReturn()
        val statusData = mapper.readTree(statusRes.response.contentAsString)["data"]
        assertThat(statusData["allowRegistration"].asBoolean()).isTrue()

        // First user registers cleanly
        val reg1 = mvc.perform(
            post("/api/v1/auth/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to "alice_overseas", "password" to "StrongPass123!")))
        ).andExpect(status().isOk).andReturn()
        val token1 = mapper.readTree(reg1.response.contentAsString)["data"]["token"].asText()
        assertThat(token1).isNotBlank()

        // Case-insensitive duplicate username rejected with 409
        mvc.perform(
            post("/api/v1/auth/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to "Alice_Overseas", "password" to "AnotherPass123!")))
        ).andExpect(status().isConflict)

        // Second user registers cleanly (multi-tenant)
        val reg2 = mvc.perform(
            post("/api/v1/auth/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to "bob_overseas", "password" to "BobStrongPass99!")))
        ).andExpect(status().isOk).andReturn()
        val token2 = mapper.readTree(reg2.response.contentAsString)["data"]["token"].asText()

        // Create a label for alice and verify bob cannot see it
        mvc.perform(
            post("/api/v1/labels")
                .header("Authorization", "Bearer $token1")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("name" to "VIP", "color" to "#145A46")))
        ).andExpect(status().isCreated)

        val bobLabels = mvc.perform(get("/api/v1/labels").header("Authorization", "Bearer $token2"))
            .andExpect(status().isOk).andReturn()
        assertThat(mapper.readTree(bobLabels.response.contentAsString)["data"].size()).isEqualTo(0)

        // Account deletion rejects wrong password
        mvc.perform(
            post("/api/v1/auth/account/delete")
                .header("Authorization", "Bearer $token1")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("password" to "wrong-password")))
        ).andExpect(status().isForbidden)
        // A typo must not look like an expired session, because clients sign out on 401.
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token1")).andExpect(status().isOk)

        // Account deletion succeeds with correct password
        mvc.perform(
            post("/api/v1/auth/account/delete")
                .header("Authorization", "Bearer $token1")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("password" to "StrongPass123!")))
        ).andExpect(status().isOk)

        // Deleted user's token is immediately invalid, and login fails
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token1"))
            .andExpect(status().isUnauthorized)
        mvc.perform(
            post("/api/v1/auth/login")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to "alice_overseas", "password" to "StrongPass123!")))
        ).andExpect(status().isUnauthorized)

        // Second user remains completely unaffected
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token2"))
            .andExpect(status().isOk)
    }

    private fun call(path: String, body: Map<String, String>, token: String? = null, expected: Int = 200): JsonNode {
        val request = post("/api/v1$path").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(body))
            // Each caller gets its own address so the per-address limits of other tests do not interfere.
            .with { it.remoteAddr = "192.0.2.${path.hashCode().and(127)}"; it }
        if (token != null) request.header("Authorization", "Bearer $token")
        val response = mvc.perform(request).andExpect(status().`is`(expected)).andReturn().response
        return mapper.readTree(response.contentAsString)["data"] ?: NullNode.instance
    }
    private fun me(token: String): JsonNode = mapper.readTree(
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString)["data"]

    @Test
    fun `password change checks the current password and signs out other sessions`() {
        val current = call("/auth/register", mapOf("username" to "carol", "password" to "OldPassword1"))["token"].asText()
        val other = call("/auth/login", mapOf("username" to "carol", "password" to "OldPassword1"))["token"].asText()
        assertThat(me(current)["hasPassword"].asBoolean()).isTrue()
        assertThat(me(current)["identityProviders"].size()).isZero()

        call("/auth/password", mapOf("currentPassword" to "nope", "newPassword" to "NewPassword1"), current, 403)
        call("/auth/password", mapOf("newPassword" to "NewPassword1"), current, 403)
        call("/auth/password", mapOf("currentPassword" to "OldPassword1", "newPassword" to "short"), current, 400)
        call("/auth/password", mapOf("currentPassword" to "OldPassword1", "newPassword" to "NewPassword1"), null, 401)
        call("/auth/password", mapOf("currentPassword" to "OldPassword1", "newPassword" to "NewPassword1"), current)

        me(current)
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $other")).andExpect(status().isUnauthorized)
        call("/auth/login", mapOf("username" to "carol", "password" to "OldPassword1"), expected = 401)
        call("/auth/login", mapOf("username" to "carol", "password" to "NewPassword1"))
    }

    @Test
    fun `recovery code resets a forgotten password once and revokes every session`() {
        val token = call("/auth/register", mapOf("username" to "dave", "password" to "Forgotten1"))["token"].asText()
        call("/auth/recover", mapOf("username" to "dave", "recoveryCode" to "0000", "newPassword" to "Recovered1"), expected = 401)
        call("/auth/recovery-code", mapOf("password" to "wrong"), token, 403)
        val replaced = call("/auth/recovery-code", mapOf("password" to "Forgotten1"), token)["recoveryCode"].asText()
        val code = call("/auth/recovery-code", mapOf("password" to "Forgotten1"), token)["recoveryCode"].asText()
        assertThat(code).matches("([0-9A-HJKMNP-TV-Z]{4}-){4}[0-9A-HJKMNP-TV-Z]{4}")
        assertThat(me(token)["hasRecoveryCode"].asBoolean()).isTrue()

        call("/auth/recover", mapOf("username" to "dave", "recoveryCode" to replaced, "newPassword" to "Recovered1"), expected = 401)
        call("/auth/recover", mapOf("username" to "carol-unknown", "recoveryCode" to code, "newPassword" to "Recovered1"), expected = 401)
        // Case and separators do not matter when typing the code back.
        val typed = code.lowercase().replace("-", " ")
        val recovered = call("/auth/recover", mapOf("username" to "dave", "recoveryCode" to typed, "newPassword" to "Recovered1"))["token"].asText()

        assertThat(me(recovered)["hasRecoveryCode"].asBoolean()).isFalse()
        mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token")).andExpect(status().isUnauthorized)
        call("/auth/recover", mapOf("username" to "dave", "recoveryCode" to code, "newPassword" to "Another123"), expected = 401)
        call("/auth/login", mapOf("username" to "dave", "password" to "Recovered1"))
    }
}
