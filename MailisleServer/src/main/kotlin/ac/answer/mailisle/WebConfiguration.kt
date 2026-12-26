package ac.answer.mailisle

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
            .excludePathPatterns("/api/v1/health", "/api/v1/system/status", "/api/v1/auth/setup", "/api/v1/auth/register", "/api/v1/auth/login", "/api/v1/auth/social/**", "/api/v1/oauth/callback/*")
    }
    override fun addCorsMappings(registry: CorsRegistry) {
        registry.addMapping("/api/v1/**").allowedOrigins(*properties.corsOrigins.toTypedArray())
            .allowedMethods("GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS")
            .allowedHeaders("Authorization", "Content-Type", "If-None-Match")
            .exposedHeaders("ETag").maxAge(3600)
    }
}

@RestControllerAdvice
class ErrorHandler {
    private val log = LoggerFactory.getLogger(javaClass)
    @ExceptionHandler(ApiException::class)
    fun api(error: ApiException) = ResponseEntity.status(error.status).body(ApiResponse<Nothing>(error.status, msg = error.message))

    @ExceptionHandler(MethodArgumentNotValidException::class, ConstraintViolationException::class,
        org.springframework.web.bind.MissingServletRequestParameterException::class,
        org.springframework.web.multipart.support.MissingServletRequestPartException::class,
        org.springframework.http.converter.HttpMessageNotReadableException::class,
        org.springframework.web.method.annotation.MethodArgumentTypeMismatchException::class,
        IllegalArgumentException::class)
    fun badInput(error: Exception) = ResponseEntity.badRequest().body(ApiResponse<Nothing>(400, msg = "请求参数无效，请检查必填内容和字段格式"))

    @ExceptionHandler(org.springframework.web.multipart.MaxUploadSizeExceededException::class)
    fun tooLarge() = ResponseEntity.status(413).body(ApiResponse<Nothing>(413,msg="邮件附件超过上传大小限制"))

    @ExceptionHandler(org.springframework.web.servlet.resource.NoResourceFoundException::class)
    fun notFound() = ResponseEntity.status(404).body(ApiResponse<Nothing>(404, msg = "请求的接口不存在"))

    @ExceptionHandler(Exception::class)
    fun unexpected(error: Exception): ResponseEntity<ApiResponse<Nothing>> {
        // Mail server errors can embed credentials or recipient data; never log raw exceptions here.
        log.error("Unhandled request failure: {}", error.javaClass.simpleName)
        return ResponseEntity.internalServerError().body(ApiResponse(500, msg = "服务暂时不可用，请重试"))
    }
}
