package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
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
        ).andExpect(status().isUnauthorized)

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
}
