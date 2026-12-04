public class Iide.FzfSearchEngine : SearchEngine, Object {
    private weak WindowSession session;
    private Iide.ProjectManager project_manager;

    private const int MAX_RESULTS = 100;

    public FzfSearchEngine (WindowSession session) {
        Object ();
        this.session = session;
        project_manager = session.project_manager;
    }

    public string search_entry_placeholder () {
        return _("Enter file name (min 3 chars)...");
    }

    public string search_progress_message () {
        return _("Searching files...");
    }

    public string search_kind () {
        return "files";
    }

    public string search_title () {
        return _("Files");
    }

    public string search_icon_name () {
        return "document-open-symbolic";
    }

    public async Gee.List<SearchResult> perform_search (string query, GLib.Cancellable cancellable) throws Error {
        var cache = yield ensure_file_cache ();

        return perform_search_sync (query, cache);
    }

    public async Gee.List<Iide.FileEntry> ensure_file_cache () {
        if (project_manager.cache_valid) {
            return project_manager.get_file_cache ();
        }

        // 1. Создаем переменную для ID обработчика
        ulong handler_id = 0;

        // 2. Используем замыкание, которое вызывает callback асинхронного метода
        handler_id = project_manager.file_cache_updated.connect (() => {
            // Отключаем сигнал сразу после срабатывания (чтобы не сработал дважды)
            SignalHandler.disconnect (project_manager, handler_id);

            // Возобновляем выполнение async метода
            ensure_file_cache.callback ();
        });

        // 3. Приостанавливаем метод
        yield;

        return project_manager.get_file_cache ();
    }

    private Gee.List<SearchResult> perform_search_sync (string current_query, Gee.List<Iide.FileEntry>? cache) {
        var all_results = new Gee.ArrayList<SearchResult> ();
        if (cache == null) {
            return all_results;
        }

        var query = current_query.down ();

        {
            foreach (var f in cache) {
                var matches = new Gee.ArrayList<MatchRange> ();
                int score = FuzzyMatch.with_positions (f.name.down (), query, matches);

                if (score > 20) {
                    all_results.add (new SearchResult (f.path,
                                                       f.relative_path,
                                                       -1,
                                                       f.name,
                                                       matches,
                                                       null,
                                                       score));
                    if (all_results.size >= MAX_RESULTS)break;
                }
            }
        }

        return all_results;
    }

}