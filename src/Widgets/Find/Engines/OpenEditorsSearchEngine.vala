/*
 * Поиск по тексту ОТКРЫТЫХ редакторов: четвёртый режим семейства
 * (files/symbols/text). Обходит карту DocumentManager (uri → TextView) и
 * читает строки прямо из буферов — без дисков, видит несохранённые правки.
 */

public class Iide.OpenEditorsSearchEngine : SearchEngine, Object {
    private weak WindowSession session;

    // Сколько находок максимум даёт одна строка/файл и весь поиск —
    // как в TextSearchEngine, чтобы поведение страниц было единообразным
    private const int MAX_PER_FILE = 50;
    private const int MAX_RESULTS = 500;

    public OpenEditorsSearchEngine (WindowSession session) {
        Object ();
        this.session = session;
    }

    public string search_entry_placeholder () {
        return _("Search text in open editors...");
    }

    public string search_progress_message () {
        return _("Searching open editors...");
    }

    public string search_kind () {
        return "editors";
    }

    public string search_title () {
        return _("Open Editors");
    }

    public string search_icon_name () {
        return "edit-find-symbolic";
    }

    public async Gee.List<SearchResult> perform_search (string query, GLib.Cancellable cancellable) throws Error {
        var results = new Gee.ArrayList<SearchResult> ();

        var needle = query.strip ().down ();
        if (needle.length == 0) {
            return results;
        }

        // Свойство объявлен non-nullable, но при открытии файла вне проекта
        // бывает не установлен — берём nullable-локалом и страхуемся
        GLib.File? project_root = session.current_project_root;

        // documents — живая карта, перестраивается обходом сетки при обращении;
        // доковые панели в неё не входят (не TextView) — это корректный скоуп
        var docs = session.document_manager.documents;

        foreach (var doc in docs.values) {
            if (cancellable.is_cancelled ()) {
                return new Gee.ArrayList<SearchResult> ();
            }

            var file = GLib.File.new_for_uri (doc.uri);
            string file_path = file.get_path () ?? doc.uri;
            string relative_path = (project_root != null)
                ? (project_root.get_relative_path (file) ?? file.get_basename () ?? file_path)
                : (file.get_basename () ?? file_path);

            // Актуальный текст буфера (включая несохранённые правки)
            var buffer = doc.source_view.buffer;
            string text = buffer.text;

            int line_num = 0;
            int matches_in_this_file = 0;

            // split('\n') совпадает с нумерацией строк буфера (0-based),
            // как read_line()-цикл у TextSearchEngine
            foreach (var line in text.split ("\n")) {
                if (cancellable.is_cancelled ()) {
                    return new Gee.ArrayList<SearchResult> ();
                }

                var line_lower = line.down ();
                var matches = new Gee.ArrayList<MatchRange> ();

                // Регистронезависимая подстрока (контент ищут подстрокой,
                // fuzzy — удел имён/команд). Все вхождения строки.
                int idx = line_lower.index_of (needle);
                if (idx < 0) {
                    line_num++;
                    continue;
                }

                int score = int.MAX;
                while (idx >= 0) {
                    matches.add (new MatchRange (idx, idx + (int) needle.length));

                    // скор по первому вхождению — формула как у substring-ветки
                    // TextSearchEngine (байтовые offset'ы, см. follow-up в плане)
                    int line_score = (idx == 0) ? 1000 + (1000 - (int) line.length)
                                                : 500 + (1000 - idx);
                    if (line_score < score) {
                        score = line_score;
                    }

                    idx = line_lower.index_of (needle, idx + (int) needle.length);
                }

                if (matches_in_this_file >= MAX_PER_FILE) {
                    break;
                }
                matches_in_this_file++;

                results.add (new SearchResult (
                    file_path,
                    relative_path,
                    line_num,
                    line,
                    matches,
                    null,
                    score
                ) { mono_preview = true });

                line_num++;
            }
        }

        results.sort ((a, b) => b.score - a.score);
        if (results.size > MAX_RESULTS) {
            var trimmed = new Gee.ArrayList<SearchResult> ();
            trimmed.add_all (results.slice (0, MAX_RESULTS));
            return trimmed;
        }

        session.logger_service.debug ("SEARCH EDITORS", "results count=" + results.size.to_string ());
        return results;
    }
}
