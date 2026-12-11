package ac.answer.mailisle

import org.jsoup.Jsoup
import org.jsoup.nodes.Element
import org.jsoup.safety.Cleaner
import org.jsoup.safety.Safelist

const val MAIL_CONTENT_VERSION = 2

/** Preserve mail presentation; no scripts, event handlers or CSS resource loads. */
internal fun mailHtml(source: String): String {
    val document = Jsoup.parse(source)
    val sheets = document.select("style").joinToString("\n") { safeSheet(it.data()) }
    document.select("[bgcolor]").forEach { element ->
        val color = element.attr("bgcolor")
        if (htmlColor.matches(color))
            element.attr("style", "background-color:$color;" + element.attr("style"))
    }
    inlineStyles(document, sheets)
    document.select("script,iframe,object,embed,form,input,button,link,meta,base,style,svg,math,template").remove()
    document.allElements.forEach { element ->
        if (element.hasAttr("style")) element.attr("style", safeDeclarations(element.attr("style")))
        if (element.hasAttr("hidden")) element.attr("style", element.attr("style") + ";display:none")
    }
    val allow = Safelist.relaxed().addTags("span", "font", "center", "thead", "tbody", "tfoot", "hr")
        .addAttributes(":all", "style", "class", "id", "dir", "lang")
        .addAttributes("table", "width", "height", "border", "cellpadding", "cellspacing", "align", "bgcolor")
        .addAttributes("td", "width", "height", "colspan", "rowspan", "align", "valign", "bgcolor")
        .addAttributes("th", "width", "height", "colspan", "rowspan", "align", "valign", "bgcolor")
        .addAttributes("font", "color", "face", "size")
        .addAttributes("img", "width", "height", "alt", "title")
        .removeProtocols("a", "href", "ftp")
        .addProtocols("img", "src", "cid", "data")
    val clean = Cleaner(allow).clean(document)
    listOf("style", "class", "id", "dir", "lang").forEach { name ->
        if (document.body().hasAttr(name)) clean.body().attr(name, document.body().attr(name))
    }
    clean.outputSettings().prettyPrint(false)
    val wrapper = Element("div")
    clean.body().attributes().forEach { wrapper.attr(it.key,it.value) }
    clean.body().childNodes().toList().forEach(wrapper::appendChild)
    clean.body().appendChild(wrapper)
    return wrapper.outerHtml()
}

private val cssProperties = setOf(
    "color", "background", "background-color", "font", "font-family", "font-size", "font-weight", "font-style",
    "line-height", "letter-spacing", "word-spacing", "text-align", "text-decoration", "text-indent",
    "white-space", "word-break", "word-wrap", "overflow-wrap", "vertical-align", "display", "visibility",
    "width", "min-width", "max-width", "height", "min-height", "max-height", "overflow", "overflow-x", "overflow-y",
    "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
    "padding", "padding-top", "padding-right", "padding-bottom", "padding-left",
    "border", "border-width", "border-style", "border-color", "border-radius", "border-collapse", "border-spacing",
    "flex-direction", "align-items", "justify-content", "gap", "row-gap", "column-gap",
    "border-top", "border-right", "border-bottom", "border-left", "table-layout", "list-style-type", "list-style-position"
)
private val htmlColor = Regex("#[a-fA-F0-9]{3,8}|[a-zA-Z]{3,25}")
private val selectorIds = Regex("#[a-zA-Z0-9_-]+")
private val selectorClasses = Regex("[.\\[:]")
private val selectorTypes = Regex("(^|[\\s>+~])[a-zA-Z][a-zA-Z0-9_-]*")
private val cssComments = Regex("/\\*.*?\\*/", RegexOption.DOT_MATCHES_ALL)
private val cssValue = Regex("[\\p{L}\\p{N}\\s#.,%()'\"+!/-]+")
private val cssFunctions = Regex("([a-zA-Z-]+)\\s*\\(")
private val cssRules = Regex("([^{}]+)\\{([^{}]*)}")
private val cssSelector = Regex("[a-zA-Z0-9_#.\\-\\s,:>*+~\\[\\]=\"']+")
private val cssImportant = Regex("!\\s*important\\s*$", RegexOption.IGNORE_CASE)
private val cssSpacing = Regex("\\s+(?![^()]*\\))")
private fun safeDeclarations(source: String): String = source.replace(cssComments, "").split(';').mapNotNull { declaration ->
    val key = declaration.substringBefore(':').trim().lowercase()
    val value = declaration.substringAfter(':', "").trim()
    if (key !in cssProperties || value.isEmpty() || value.length > 500 || !cssValue.matches(value) ||
        cssFunctions.findAll(value).any { it.groupValues[1].lowercase() !in setOf("rgb", "rgba", "hsl", "hsla", "calc", "min", "max", "clamp") }) null
    else "$key:$value"
}.joinToString(";")
private fun safeSheet(source: String): String = cssRules.findAll(withoutAtRules(source.replace(cssComments, ""))).mapNotNull { rule ->
    val selector = rule.groupValues[1].trim()
    val declarations = safeDeclarations(rule.groupValues[2])
    if (selector.length > 300 || !cssSelector.matches(selector) || declarations.isEmpty()) null else "$selector{$declarations}"
}.joinToString("\n")


private data class CssDeclaration(val property: String, val value: String, val important: Boolean)
private fun parseDeclarations(source: String): List<CssDeclaration> = buildList {
    safeDeclarations(source).split(';').filter { it.contains(':') }.forEach { declaration ->
        val property = declaration.substringBefore(':')
        val raw = declaration.substringAfter(':')
        val suffix = cssImportant.find(raw)
        val value = (suffix?.let { raw.substring(0, it.range.first) } ?: raw).trim()
        val important = suffix != null
        val parts = if (property == "margin" || property == "padding") value.split(cssSpacing) else emptyList()
        if (parts.size in 1..4) {
            val top = parts[0]
            val right = parts.getOrElse(1) { top }
            add(CssDeclaration("$property-top", top, important))
            add(CssDeclaration("$property-right", right, important))
            add(CssDeclaration("$property-bottom", parts.getOrElse(2) { top }, important))
            add(CssDeclaration("$property-left", parts.getOrElse(3) { right }, important))
        } else {
            add(CssDeclaration(property, value, important))
        }
    }
}

private data class CssValue(val value: String, val important: Boolean, val priority: Int, val order: Int)
private fun inlineStyles(document: org.jsoup.nodes.Document, sheets: String) {
    val values = mutableMapOf<Element, MutableMap<String,CssValue>>()
    var order = 0
    fun apply(element: Element, declarations: List<CssDeclaration>, priority: Int) {
        val properties = values.getOrPut(element) { linkedMapOf() }
        declarations.forEach { (property, value, important) ->
            val next = CssValue(value,important,priority,order++)
            val old = properties[property]
            if (old == null || compareValuesBy(next,old,{it.important},{it.priority},{it.order}) >= 0) properties[property] = next
        }
    }
    cssRules.findAll(sheets).forEach { rule ->
        val declarations = parseDeclarations(rule.groupValues[2])
        rule.groupValues[1].split(',').forEach { selector ->
            val priority = selectorIds.findAll(selector).count()*10000 +
                selectorClasses.findAll(selector).count()*100 + selectorTypes.findAll(selector).count()
            runCatching { document.select(selector.trim()) }.getOrNull()?.forEach { apply(it,declarations,priority) }
        }
    }
    document.allElements.forEach { apply(it,parseDeclarations(it.attr("style")),1000000) }
    values.forEach { (element, properties) ->
        element.attr("style", properties.entries.joinToString(";") { "${it.key}:${it.value.value}" })
    }
}

private fun withoutAtRules(source: String): String {
    val result = StringBuilder()
    var i = 0
    while (i < source.length) {
        if (source[i] != '@') { result.append(source[i++]); continue }
        while (i < source.length && source[i] != '{' && source[i] != ';') i++
        if (i < source.length && source[i] == ';') { i++; continue }
        var depth = 0
        do {
            if (i >= source.length) break
            if (source[i] == '{') depth++
            if (source[i] == '}') depth--
            i++
        } while (depth > 0)
    }
    return result.toString()
}
