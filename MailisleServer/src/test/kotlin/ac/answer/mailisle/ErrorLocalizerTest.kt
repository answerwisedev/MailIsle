package ac.answer.mailisle

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

class ErrorLocalizerTest {
    @Test
    fun `detects language preference from Accept-Language header`() {
        assertFalse(ErrorLocalizer.prefersEnglish(null))
        assertFalse(ErrorLocalizer.prefersEnglish(""))
        assertFalse(ErrorLocalizer.prefersEnglish("zh-CN,zh;q=0.9,en;q=0.8"))
        assertTrue(ErrorLocalizer.prefersEnglish("en"))
        assertTrue(ErrorLocalizer.prefersEnglish("en-US,en;q=0.9"))
        assertTrue(ErrorLocalizer.prefersEnglish("fr-FR,fr;q=0.9"))
    }

    @Test
    fun `translates static and parameterized error messages when English is preferred`() {
        assertEquals(
            "Incorrect username or password.",
            ErrorLocalizer.localize("用户名或密码不正确", "en-US"),
        )
        assertEquals(
            "用户名或密码不正确",
            ErrorLocalizer.localize("用户名或密码不正确", "zh-CN"),
        )
        assertEquals(
            "用户名或密码不正确",
            ErrorLocalizer.localize("用户名或密码不正确", null),
        )
        assertEquals(
            "Translation service returned an error (HTTP 502).",
            ErrorLocalizer.localize("翻译服务返回错误（HTTP 502）", "en"),
        )
        assertEquals(
            "Unsupported target language: xx",
            ErrorLocalizer.localize("暂不支持的目标语言：xx", "en"),
        )
        assertEquals(
            "External image returned HTTP 403.",
            ErrorLocalizer.localize("外部图片返回 HTTP 403", "en"),
        )
    }
}
