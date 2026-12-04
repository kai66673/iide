/*
 * Провайдер команд для Quick Access (режим '>'): источник — AppActionsManager,
 * тот же контракт SearchEngine/SearchResult, что у остальных режимов.
 * Невыполнимые действия (can_execute() == false) не скрываются — помечаются
 * executable=false, окно показывает их затемнёнными (решение пользователя
 * из плана search-open-editors).
 */

public class Iide.CommandResult : SearchResult {
    public weak Iide.AppAction? action { get; set; }
    public bool executable { get; set; default = true; }

    public CommandResult (string action_id, string meta, string title,
                          Gee.List<MatchRange>? matches, int score) {
        Object (
            file_path: "app://" + action_id, // псевдо-путь: dispatch в QuickAccess
            relative_path: meta,             // категория · шорткат
            line_number: -1,                 // «без строки» — семантика SearchResultItem
            line_content: title,
            matches: matches,
            icon_widget: null,
            score: score
        );
    }
}

public class Iide.CommandsSearchEngine : SearchEngine, Object {
    public CommandsSearchEngine () {
        Object ();
    }

    public string search_entry_placeholder () {
        return _("Type a command...");
    }

    public string search_progress_message () {
        return _("Searching commands...");
    }

    public string search_kind () {
        return "commands";
    }

    public string search_title () {
        return _("Commands");
    }

    public string search_icon_name () {
        return "applications-system-symbolic";
    }

    // name — " — description" (то, что показывает строка результата)
    private string display_of (Iide.AppAction action) {
        var title = action.name;
        if (action.description != null && action.description != "") {
            title += " — " + action.description;
        }
        return title;
    }

    // категория · шорткат (правая/вторая строка результата)
    private string meta_of (Iide.AppAction action) {
        string meta = action.category ?? "";
        string? shortcut = action.shortcut;
        if (shortcut != null && shortcut != "") {
            meta = meta == "" ? shortcut : meta + " · " + shortcut;
        }
        return meta;
    }

    public async Gee.List<SearchResult> perform_search (string query, GLib.Cancellable cancellable) throws Error {
        var results = new Gee.ArrayList<SearchResult> ();
        var actions = Iide.AppActionsManager.get_instance ().get_all_actions ();
        string q = query.strip ();

        if (q.length == 0) {
            // Пустой запрос — весь список команд, как в VS Code (порядок:
            // категория, затем имя; MRU-ранжирование — возможный будущий апгрейд)
            foreach (var action in actions) {
                var cr = new CommandResult (action.id, meta_of (action), display_of (action), null, 0);
                cr.action = action;
                cr.executable = action.can_execute ();
                results.add (cr);
            }
            results.sort ((a, b) => {
                int c = a.relative_path.ascii_casecmp (b.relative_path);
                if (c != 0) {
                    return c;
                }
                return a.line_content.ascii_casecmp (b.line_content);
            });
            return results;
        }

        foreach (var action in actions) {
            var matches = new Gee.ArrayList<MatchRange> ();
            int score = FuzzyMatch.with_positions (display_of (action), q, matches);
            if (score == 0) {
                // имя не зацепили — пробуем категорию (слабый скор, чтобы
                // попадание по категории было ниже совпадения по имени)
                int cat_score = FuzzyMatch.with_positions (action.category ?? "", q, matches);
                score = cat_score / 2;
            }
            if (score > 0) {
                var cr = new CommandResult (action.id, meta_of (action), display_of (action), matches, score);
                cr.action = action;
                cr.executable = action.can_execute ();
                results.add (cr);
            }
        }

        // выполнимые — выше невыполнимых при равном скоринге, затем по score
        results.sort ((a, b) => {
            var ca = a as CommandResult;
            var cb = b as CommandResult;
            int sens = (cb.executable ? 1 : 0) - (ca.executable ? 1 : 0);
            if (sens != 0) {
                return sens;
            }
            return cb.score - ca.score;
        });

        return results;
    }
}
