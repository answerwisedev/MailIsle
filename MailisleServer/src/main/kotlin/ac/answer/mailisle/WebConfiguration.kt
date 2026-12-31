package ac.answer.mailisle

import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.ConstraintViolationException
import org.slf4j.LoggerFactory
import org.springframework.context.annotation.Configuration
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.MethodArgumentNotValidException
import org.springframework.web.bind.annotation.ExceptionHandler
import org.springframework.web.bind.annotation.RestControllerAdvice
import org.springframework.web.servlet.config.annotation.CorsRegistry
import org.springframework.web.servlet.config.annotation.InterceptorRegistry
import org.springframework.web.servlet.config.annotation.WebMvcConfigurer

@Configuration
class WebConfiguration(private val auth: AuthInterceptor, private val properties: MailProperties) : WebMvcConfigurer {
    override fun addInterceptors(registry: InterceptorRegistry) {
        registry.addInterceptor(auth).addPathPatterns("/api/v1/**")
            .excludePathPatterns(
                "/api/v1/health",
                "/api/v1/system/status",
                "/api/v1/system/metrics",
                "/api/v1/system/keys/**",
                "/api/v1/auth/setup",
                "/api/v1/auth/register",
                "/api/v1/auth/login",
                "/api/v1/auth/demo",
                "/api/v1/auth/recover",
                "/api/v1/auth/social/**",
                "/api/v1/oauth/callback/*",
                "/api/v1/oauth/mcp/register",
                "/api/v1/oauth/mcp/authorize",
                "/api/v1/oauth/mcp/token",
                "/api/v1/mcp",
                "/api/v1/mcp/oauth",
                "/api/v1/mcp/.well-known/glama.json",
            )
    }
    override fun addCorsMappings(registry: CorsRegistry) {
        // Public CORS for standard MCP OAuth 2.1 discovery, DCR, token exchange, and remote MCP endpoints
        // (required by browser-based MCP clients such as Claude Web, ChatGPT Web, and MCP Inspector).
        for (pattern in listOf("/.well-known/**", "/api/v1/oauth/mcp/register", "/api/v1/oauth/mcp/token", "/api/v1/mcp", "/api/v1/mcp/oauth")) {
            registry.addMapping(pattern)
                .allowedOrigins("*")
                .allowedMethods("GET", "POST", "DELETE", "OPTIONS")
                .allowedHeaders("Authorization", "Content-Type", "Accept", "MCP-Protocol-Version", "Mcp-Session-Id", "Accept-Language")
                .exposedHeaders("WWW-Authenticate", "Mcp-Session-Id")
                .maxAge(3600)
        }
        registry.addMapping("/api/v1/**").allowedOrigins(*properties.corsOrigins.toTypedArray())
            .allowedMethods("GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS")
            .allowedHeaders("Authorization", "Content-Type", "If-None-Match", "Accept-Language")
            .exposedHeaders("ETag").maxAge(3600)
    }
}

@RestControllerAdvice
class ErrorHandler {
    private val log = LoggerFactory.getLogger(javaClass)
    private fun msg(raw: String, request: HttpServletRequest): String =
        ErrorLocalizer.localize(raw, request.getHeader("Accept-Language"))

    @ExceptionHandler(ApiException::class)
    fun api(error: ApiException, request: HttpServletRequest) =
        ResponseEntity.status(error.status).body(ApiResponse<Nothing>(error.status, msg = msg(error.message, request)))

    @ExceptionHandler(MethodArgumentNotValidException::class, ConstraintViolationException::class,
        org.springframework.web.bind.MissingServletRequestParameterException::class,
        org.springframework.web.multipart.support.MissingServletRequestPartException::class,
        org.springframework.http.converter.HttpMessageNotReadableException::class,
        org.springframework.web.method.annotation.MethodArgumentTypeMismatchException::class,
        IllegalArgumentException::class)
    fun badInput(error: Exception, request: HttpServletRequest) =
        ResponseEntity.badRequest().body(ApiResponse<Nothing>(400, msg = msg("请求参数无效，请检查必填内容和字段格式", request)))

    @ExceptionHandler(org.springframework.web.multipart.MaxUploadSizeExceededException::class)
    fun tooLarge(request: HttpServletRequest) =
        ResponseEntity.status(413).body(ApiResponse<Nothing>(413, msg = msg("邮件附件超过上传大小限制", request)))

    @ExceptionHandler(org.springframework.web.servlet.resource.NoResourceFoundException::class)
    fun notFound(request: HttpServletRequest) =
        ResponseEntity.status(404).body(ApiResponse<Nothing>(404, msg = msg("请求的接口不存在", request)))

    @ExceptionHandler(Exception::class)
    fun unexpected(error: Exception, request: HttpServletRequest): ResponseEntity<ApiResponse<Nothing>> {
        // Mail server errors can embed credentials or recipient data; never log raw exceptions here.
        log.error("Unhandled request failure: {}", error.javaClass.simpleName)
        return ResponseEntity.internalServerError().body(ApiResponse(500, msg = msg("服务暂时不可用，请重试", request)))
    }
}
