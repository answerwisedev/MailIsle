package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.jsoup.Jsoup
import org.junit.jupiter.api.Test

class MailHtmlTest {
    @Test fun `preserves original nested table layout and inlines safe styles`() {
        val result = mailHtml("""<html><head><style>body{color:#123456}.card{background:#eef2ff;padding:20px}td{font-size:14px}</style></head>
            <body><table class='card' width='600' cellpadding='8'><tr><td colspan='2'><table><tr><td>正文</td></tr></table></td></tr></table></body></html>""")
        val document = Jsoup.parse(result)
        assertThat(document.select("table")).hasSize(2)
        assertThat(document.selectFirst(".card")!!.attr("style")).contains("background:#eef2ff","padding-top:20px")
        assertThat(document.selectFirst("td")!!.attr("colspan")).isEqualTo("2")
        assertThat(document.select("td").last()!!.attr("style")).contains("font-size:14px")
        assertThat(document.body().text()).isEqualTo("正文")
    }
    @Test fun `CSS priority respects specificity inline styles and important declarations`() {
        val result = Jsoup.parse(mailHtml("""<style>p{color:red}.card{color:blue}#content{color:green}p{font-size:16px!important}</style>
            <p id='content' class='card' style='color:purple;font-size:12px'>文本</p>"""))
        assertThat(result.selectFirst("p")!!.attr("style")).contains("color:purple","font-size:16px")
    }
    @Test fun `removes executable content remote CSS and unsafe attributes`() {
        val result = mailHtml("""<style>@import 'https://tracker.invalid/a.css'; .bad{background-image:url(https://tracker.invalid/pixel);color:red}</style>
            <script>secret()</script><iframe src='https://tracker.invalid/frame'></iframe><form><input></form>
            <p class='bad' onclick='steal()' style='width:expression(1);background:url(https://tracker.invalid/bg);position:fixed'>安全文字</p>
            <img src='cid:logo@test'><a href='javascript:steal()'>链接</a>""")
        assertThat(result).doesNotContain("<script","<iframe","<form","<input","onclick","javascript:","expression(","url(","tracker.invalid","position:fixed")
        assertThat(result).contains("安全文字","cid:logo@test","color:red")
    }
    @Test fun `unsupported media rules do not become global rules and hidden preheaders stay hidden`() {
        val result = Jsoup.parse(mailHtml("""<style>@media(max-width:500px){p{color:red}}p{font-size:14px}</style>
            <div hidden>预览文字</div><p>正文</p>"""))
        assertThat(result.selectFirst("p")!!.attr("style")).contains("font-size:14px").doesNotContain("color:red")
        assertThat(result.selectFirst("div[style*=display]")!!.attr("style")).contains("display:none")
    }
    @Test fun `spacing shorthands take part in the longhand cascade`() {
        val document = Jsoup.parse(mailHtml("<style>p.card{margin-top:40px}*{margin:0}</style><p class='card' style='padding:10px 20px;padding-left:30px'>正文</p>"))
        assertThat(document.selectFirst("p")!!.attr("style")).contains("margin-top:40px","margin-bottom:0","padding-top:10px","padding-right:20px","padding-left:30px")
    }
    @Test fun `extractCleanMailSnippet strips logo alt lines, dividers, URLs, and hidden preheaders`() {
        val textSnippet = extractCleanMailSnippet(
            "MicrosoftEdge horizontal logo\nYour product, LeafRead Web Clipper, is now available\n=========================\n[image: badge] https://example.com/track\n> quoted old text",
            null,
        )
        assertThat(textSnippet).isEqualTo("Your product, LeafRead Web Clipper, is now available")

        val htmlSnippet = extractCleanMailSnippet(
            null,
            """<html><body><div style="display:none">Hidden preheader</div><img alt="Brand Logo" src="https://x.test/a.png"><p>Hello from MailIsle</p><p>--------</p></body></html>""",
        )
        assertThat(htmlSnippet).isEqualTo("Hello from MailIsle")
    }

}
