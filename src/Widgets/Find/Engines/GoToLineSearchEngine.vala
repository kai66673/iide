/*
 * Провайдер ':' Quick Access: переход на строку ТЕКУЩЕГО редактора
 * (как Ctrl+G в VS Code). Форматы: "42" (1-based, как показывает UI),
 * "42:15" (колонка тоже 1-based), "+10"/"-5" — относительный сдвиг от
 * курсора (опционально ":колонка"). Один результат-превью со строкой
 * буфера; прыжок — штатным dispatch'ом QuickAccess
 * (open_document_with_selection), позиция курсора — нулевым MatchRange.
 */

public class Iide.GoToLineSearchEngine : SearchEngine, Object {
    private weak WindowSession session;

    public GoToLineSearchEngine (WindowSession session) {
        Object ();
        this.session = session;
    }

    public string search_entry_placeholder () {
        return _("Go to line: 42, 42:15, or +5 / -5 relative...");
    }

    public string search_progress_message () {
        return _("Resolving line...");
    }

    public string search_kind () {
        return "goto-line";
    }

    public string search_title () {
        return _("Go to Line");
    }

    public string search_icon_name () {
        return "go-jump-symbolic";
    }

    // ручной парсер «[+-]?\d+(:\d+)?» — Regex в проекте не используется,
    // гонять PCRE ради одной формы запроса не стоит
    private bool parse (string q, out int64 line_n, out int64 col_n, out bool relative) {
        line_n = 0;
        col_n = 0;
        relative = false;

        int pos = 0;
        if (q.has_prefix ("+")) {
            relative = true;
            pos = 1;
        } else if (q.has_prefix ("-")) {
            relative = true;
            line_n = -1; // знак запоминаем множителем ниже
            pos = 1;
        }

        bool any = false;
        int64 n = 0;
        while (pos < q.length && q[pos] >= '0' && q[pos] <= '9') {
            n = n * 10 + (q[pos] - '0');
            any = true;
            pos++;
        }
        if (!any) {
            return false;
        }
        if (line_n < 0) {
            n = -n;
        }
        line_n = n;

        if (pos < q.length) {
            if (q[pos] != ':') {
                return false;
            }
            pos++;

            any = false;
            int64 c = 0;
            while (pos < q.length && q[pos] >= '0' && q[pos] <= '9') {
                c = c * 10 + (q[pos] - '0');
                any = true;
                pos++;
            }
            if (!any || pos != q.length) {
                return false;
            }
            col_n = c;
        }

        return true;
    }

    public async Gee.List<SearchResult> perform_search (string query, GLib.Cancellable cancellable) throws Error {
        var results = new Gee.ArrayList<SearchResult> ();

        var win = session.window;
        if (win == null) {
            return results;
        }
        var tv = win.get_active_text_view ();
        if (tv == null) {
            return results;
        }

        var buffer = tv.source_view.buffer;

        int64 line_n, col_n;
        bool relative;
        if (!parse (query.strip (), out line_n, out col_n, out relative)) {
            return results;
        }

        int line_count = buffer.get_line_count ();

        int target;
        if (relative) {
            Gtk.TextIter cursor;
            buffer.get_iter_at_mark (out cursor, buffer.get_insert ());
            target = cursor.get_line () + (int) line_n;
        } else {
            // абсолютный номер пользователь вводит 1-based (как рисует UI и
            // SearchResultItem), внутрь — 0-based (вся семья SearchResult)
            if (line_n < 1) {
                return results;
            }
            target = (int) (line_n - 1);
        }
        target = target.clamp (0, line_count - 1);

        // колонка: пользовательская 1-based → символьный offset 0-based
        // (get_iter_at_line_offset ждёт СИМВОЛЫ — парсер колонок и есть символьный)
        Gtk.TextIter ls, le;
        buffer.get_iter_at_line (out ls, target);
        le = ls;
        le.forward_to_line_end ();
        int line_chars = le.get_line_offset ();
        int column = ((int) col_n - 1).clamp (0, line_chars);

        string line_text = buffer.get_slice (ls, le, false);

        var file = GLib.File.new_for_uri (tv.uri);
        string file_path = file.get_path () ?? tv.uri;

        // нулевой MatchRange: dispatch QuickAccess поставит курсор в column
        // (select_range(start==end) выделения не даёт), подсветки не будет
        var matches = new Gee.ArrayList<MatchRange> ();
        matches.add (new MatchRange (column, column));

        results.add (new SearchResult (
            file_path,
            file.get_basename () ?? file_path,
            target,
            line_text.strip () == "" ? _("(blank line)") : line_text,
            matches,
            null,
            1000
        ) { mono_preview = true });

        return results;
    }
}
