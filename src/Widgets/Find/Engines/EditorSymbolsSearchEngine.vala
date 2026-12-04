/*
 * Провайдер '@' Quick Access: символы ТЕКУЩЕГО редактора (как '@' в VS Code).
 * Источник — Tree-sitter аутлайн через SourceView.get_full_outline() (тот же
 * путь, что у BreadcrumbSymbolOutlineNavigator): синхронно, без LSP, работает
 * и для файлов без LSP-сервера. Деревьевидная иерархия flatt-ится в список с
 * визуальным отступом (2 пробела/уровень), контейнер символа едет в
 * relative_path (вторая строка результата).
 */

public class Iide.EditorSymbolsSearchEngine : SearchEngine, Object {
    private weak WindowSession session;

    private const int MAX_RESULTS = 300;

    public EditorSymbolsSearchEngine (WindowSession session) {
        Object ();
        this.session = session;
    }

    public string search_entry_placeholder () {
        return _("Go to symbol in current editor...");
    }

    public string search_progress_message () {
        return _("Collecting editor symbols...");
    }

    public string search_kind () {
        return "editor-symbols";
    }

    public string search_title () {
        return _("Editor Symbols");
    }

    public string search_icon_name () {
        return "view-list-symbolic";
    }

    // плоская запись аутлайна: struct SourceNodeItem — boxed, поэтому данные
    // копируем в свой class (seq — порядковый номер обхода для порядка)
    private class FlatSymbol {
        public string name;
        public string padded;    // name с отступом за глубину
        public string type;      // тип TS ("class", "function_declaration", ...) — под ImageFactory.create_for_ts
        public int line;         // 0-based, как вся семья SearchResult
        public int column;       // стартовая колонка (байтовая, как в goto() у breadrumb'ов)
        public string container; // цепочка родителей через '.', "" если верхний уровень
        public int seq;
    }

    private void flatten (Gee.List<SourceNodeItem?> items, int depth, string container,
                          Gee.ArrayList<FlatSymbol> into) {
        foreach (var sym in items) {
            if (sym == null) {
                continue;
            }

            var fs = new FlatSymbol ();
            fs.name = sym.name;
            fs.padded = string.nfill (depth * 2, ' ') + sym.name;
            fs.type = sym.type ?? "";
            fs.line = (int) sym.start_point.row;
            fs.column = (int) sym.start_point.column;
            fs.container = container;
            fs.seq = into.size;
            into.add (fs);

            if (sym.children != null && sym.children.size > 0) {
                string child_container = container == "" ? sym.name : container + "." + sym.name;
                flatten (sym.children, depth + 1, child_container, into);
            }
        }
    }

    public async Gee.List<SearchResult> perform_search (string query, GLib.Cancellable cancellable) throws Error {
        var results = new Gee.ArrayList<SearchResult> ();

        var win = session.window;
        if (win == null) {
            return results;
        }

        // активный редактор снимается в момент запроса: пользователь мог
        // переключить вкладку, не закрывая Quick Access
        var tv = win.get_active_text_view ();
        if (tv == null) {
            return results;
        }

        var flat = new Gee.ArrayList<FlatSymbol> ();
        flatten (tv.source_view.get_full_outline (), 0, "", flat);

        var file = GLib.File.new_for_uri (tv.uri);
        string file_path = file.get_path () ?? tv.uri;
        string basename = file.get_basename () ?? file_path;

        string q = query.strip ();
        foreach (var fs in flat) {
            if (cancellable.is_cancelled ()) {
                return new Gee.ArrayList<SearchResult> ();
            }

            var matches = new Gee.ArrayList<MatchRange> ();
            int indent = (int) fs.padded.length - (int) fs.name.length;
            int score;

            if (q.length == 0) {
                // пустой запрос — весь аутлайн в документном порядке (скор
                // монотонно убывает с seq, порядок сохраняет sort'ом ниже)
                score = 1000 - fs.seq;
            } else {
                // матчим по ИМЕНИ без отступа (иначе ведущие пробелы жгут скор);
                // позиции затем сдвигаем на ширину отступа для подсветки
                score = FuzzyMatch.with_positions (fs.name, q, matches);
                if (score == 0) {
                    continue;
                }
                if (indent > 0) {
                    var shifted = new Gee.ArrayList<MatchRange> ();
                    foreach (var m in matches) {
                        shifted.add (new MatchRange (m.start + indent, m.end + indent));
                    }
                    matches = shifted;
                }
            }

            results.add (new SearchResult (
                file_path,
                fs.container == "" ? basename : fs.container,
                fs.line,
                fs.padded,
                matches,
                ImageFactory.create_for_ts (fs.type),
                score
            ));

            if (results.size >= MAX_RESULTS) {
                break;
            }
        }

        if (q.length > 0) {
            // при пустом запросе порядок документный — sort не нужен;
            // при фильтре: скор, затем порядок в файле (стабильности sort не обещает)
            results.sort ((a, b) => {
                if (a.score != b.score) {
                    return b.score - a.score;
                }
                if (a.line_number != b.line_number) {
                    return a.line_number - b.line_number;
                }
                return a.line_content.ascii_casecmp (b.line_content);
            });
        }

        return results;
    }
}
