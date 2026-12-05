/*
 * Лёгкий markdown-рендерер для пузырей чата без внешних зависимостей:
 * текст разбирается на блоки (абзац / заголовок / fenced-код / горизонтальная
 * линия), инлайн-стили (жирный, курсив, code, зачёркнутый) превращаются в
 * Pango markup. Ссылки остаются текстом (label selectable — скопировать можно).
 * Незакрытый ```-блок трактуется как код до конца текста — важно при
 * стриминге, когда закрывающая тройка ещё не пришла.
 */

public class Iide.MarkdownBlock : GLib.Object {
    public bool is_code { get; set; default = false; }
    public bool is_rule { get; set; default = false; }
    public int heading { get; set; default = 0; } // 0 = обычный текст, 1..4 уровень
    public string text { get; set; default = ""; }
}

public class Iide.Markdown : GLib.Object {

    public static Gee.ArrayList<MarkdownBlock> parse (string src) {
        var blocks = new Gee.ArrayList<MarkdownBlock> ();
        var para = new StringBuilder ();
        var code = new StringBuilder ();
        bool in_code = false;
        string fence = "";

        string[] lines = src.split ("\n");
        foreach (var raw in lines) {
            var line = raw;
            if (line.has_suffix ("\r")) {
                line = line.substring (0, line.length - 1);
            }
            var t = line.strip ();

            if (!in_code) {
                if (t.has_prefix ("```") || t.has_prefix ("~~~")) {
                    flush_para (para, blocks);
                    in_code = true;
                    fence = t.substring (0, 3);
                    code.truncate ();
                    continue;
                }
                int lvl = 0;
                while (lvl < t.length && lvl < 5 && t[lvl] == '#') {
                    lvl++;
                }
                if (lvl >= 1 && lvl <= 4 && lvl < t.length && t[lvl] == ' ') {
                    flush_para (para, blocks);
                    var b = new MarkdownBlock ();
                    b.heading = lvl;
                    b.text = t.substring (lvl + 1);
                    blocks.add (b);
                    continue;
                }
                if (t == "---" || t == "***" || t == "___") {
                    flush_para (para, blocks);
                    var b = new MarkdownBlock ();
                    b.is_rule = true;
                    blocks.add (b);
                    continue;
                }
                if (t.has_prefix ("- ") || t.has_prefix ("* ")) {
                    // маркер списка — унифицируем в юникод-точку
                    para.append ("• ");
                    para.append (t.substring (2));
                    para.append_c ('\n');
                    continue;
                }
                if (t == "") {
                    flush_para (para, blocks);
                    continue;
                }
                // кавычки цитаты просто снимаем — стиль различим по контексту
                if (t.has_prefix ("> ")) {
                    line = t.substring (2);
                }
                para.append (line);
                para.append_c ('\n');
            } else {
                if (t.has_prefix (fence)) {
                    var b = new MarkdownBlock ();
                    b.is_code = true;
                    b.text = code.str.chomp ();
                    blocks.add (b);
                    in_code = false;
                    continue;
                }
                code.append (line);
                code.append_c ('\n');
            }
        }
        if (in_code) {
            // незакрытый блок при стриминге
            var b = new MarkdownBlock ();
            b.is_code = true;
            b.text = code.str.chomp ();
            blocks.add (b);
        }
        flush_para (para, blocks);
        return blocks;
    }

    private static void flush_para (StringBuilder para, Gee.ArrayList<MarkdownBlock> blocks) {
        var s = para.str.strip ();
        para.truncate ();
        if (s == "") {
            return;
        }
        var b = new MarkdownBlock ();
        b.text = s;
        blocks.add (b);
    }

    // Инлайн-разметка: исходный текст абзаца (можно многострочный) -> Pango markup
    public static string inline_markup (string s) {
        // 1) экранирование Pango-спецсимволов СНАЧАЛА: escape_text заменяет и
        //    управляющие символы entity-ами, поэтому плейсхолдеры вводим уже
        //    после экранирования (их escape_text не тронет)
        var esc = GLib.Markup.escape_text (s);

        // 2) защищаем `инлайн-код` от остальной разметки плейсхолдерами \x01N\x02
        var spans = new Gee.ArrayList<string> ();
        var kept = new StringBuilder ();
        int i = 0;
        while (i < esc.length) {
            if (esc[i] == '`') {
                int line_end = esc.index_of ("\n", i);
                if (line_end < 0) {
                    line_end = esc.length;
                }
                int close = esc.index_of ("`", i + 1);
                if (close >= 0 && close < line_end) {
                    spans.add (esc.substring (i + 1, close - i - 1)); // уже экранировано
                    kept.append_printf ("\u0001%d\u0002", spans.size - 1);
                    i = close + 1;
                    continue;
                }
            }
            // побайтовое копирование — сохраняем многобайтные последовательности UTF-8
            kept.append (esc.substring (i, 1));
            i++;
        }

        // 3) инлайн-стили
        var styled = kept.str;
        styled = re_replace (styled, "\\*\\*([^\\n]+?)\\*\\*", "<b>\\1</b>");
        styled = re_replace (styled, "__([^_\\n]+)__", "<b>\\1</b>");
        styled = re_replace (styled, "~~([^~\\n]+)~~", "<s>\\1</s>");
        styled = re_replace (styled, "\\*([^*\\n]+)\\*", "<i>\\1</i>");
        styled = re_replace (styled, "\\b_([^_\\n]+)_\\b", "<i>\\1</i>");

        // 4) возврат защищённых span'ов (их содержимое уже экранировано)
        var res = new StringBuilder ();
        int p = 0;
        while (true) {
            int m = styled.index_of ("\u0001", p);
            if (m < 0) {
                res.append (styled.substring (p));
                break;
            }
            int m2 = styled.index_of ("\u0002", m);
            if (m2 < 0) {
                res.append (styled.substring (p));
                break;
            }
            int idx = int.parse (styled.substring (m + 1, m2 - m - 1));
            res.append (styled.substring (p, m - p));
            res.append ("<tt>");
            res.append (idx < spans.size ? spans[idx] : "");
            res.append ("</tt>");
            p = m2 + 1;
        }
        return res.str;
    }

    private static string re_replace (string subject, string pattern, string replacement) {
        try {
            var re = new GLib.Regex (pattern);
            return re.replace (subject, -1, 0, replacement);
        } catch (GLib.RegexError e) {
            warning ("Markdown: regex failed: %s", e.message);
            return subject;
        }
    }

    // Оборачивание готового inline-markup в заголовок
    public static string heading_markup (int level, string inline) {
        switch (level) {
        case 1:
            return "<span weight=\"bold\" size=\"x-large\">" + inline + "</span>";
        case 2:
            return "<span weight=\"bold\" size=\"large\">" + inline + "</span>";
        default:
            return "<span weight=\"bold\">" + inline + "</span>";
        }
    }
}
