/*
 * Единое окно быстрого доступа в стиле VS Code Ctrl+P (решение пользователя
 * из плана search-open-editors): без префикса — файлы проекта (fzf),
 * '>' — команды приложения. Невыполнимые команды показываются затемнёнными.
 * Пустой запрос: файлы — MRU недавних документов, команды — весь список.
 *
 * Движки переиспользуют контракт SearchEngine/SearchResult; строки рисует
 * тот же SearchResultItem, что и страницы SearchWindow. Точки входа:
 * app.fuzzy-finder (Ctrl+P, без префикса) и app.command-palette
 * (Ctrl+Shift+P, предзапол '>'). Префиксы '@'/'#' (символы файла/workspace)
 * и ':' (строка) — этап 2b плана.
 */

public class Iide.QuickAccess : Adw.Window {
    private weak Iide.WindowSession session;

    private Gtk.SearchEntry entry;
    private GLib.ListStore store;
    private Gtk.SingleSelection selection;
    private Gtk.ListView list_view;

    // движки живут вместе с окном; кэш файлов — общий (ProjectManager)
    private Iide.FzfSearchEngine? files_engine = null;
    private Iide.CommandsSearchEngine? commands_engine = null;

    private uint debounce_id = 0;
    // отбраковка устаревших ответов асинхронных движков (пересекли новый запрос)
    private int search_generation = 0;

    public QuickAccess (Iide.WindowSession session, string prefill = "") {
        Object (
            transient_for: session.window,
            modal: true
        );
        this.session = session;
        set_default_size (640, 460);
        add_css_class ("quick-access");

        var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);

        entry = new Gtk.SearchEntry () {
            hexpand = true,
            placeholder_text = _("Open a file by name... ('>' for commands)")
        };
        entry.margin_start = 10;
        entry.margin_end = 10;
        entry.margin_top = 8;
        entry.margin_bottom = 4;
        content.append (entry);

        content.append (new Gtk.Separator (Gtk.Orientation.HORIZONTAL));

        store = new GLib.ListStore (typeof (SearchResult));
        selection = new Gtk.SingleSelection (store);

        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((item) => {
            var list_item = item as Gtk.ListItem;
            list_item.child = new SearchResultItem ();
        });
        factory.bind.connect ((item) => {
            var list_item = item as Gtk.ListItem;
            var row = list_item.child as SearchResultItem;
            var result = (SearchResult) list_item.item;

            // рядки переиспользуются ListView — не донести затемнение с прошлого bind
            row.remove_css_class ("dim-label");
            if (result is CommandResult) {
                var cr = (CommandResult) result;
                if (!cr.executable) {
                    row.add_css_class ("dim-label"); // «показывать неактивными»
                }
            }
            row.bind_search_result (result);
        });

        list_view = new Gtk.ListView (selection, factory) {
            show_separators = true
        };
        var scrolled = new Gtk.ScrolledWindow () {
            vexpand = true
        };
        scrolled.set_child (list_view);
        content.append (scrolled);

        set_content (content);

        entry.search_changed.connect (on_search_changed);
        entry.activate.connect (() => {
            activate_selected ();
        });
        list_view.activate.connect ((position) => {
            activate_selected ();
        });

        var key_ctrl = new Gtk.EventControllerKey ();
        key_ctrl.key_pressed.connect ((keyval, keycode, state) => {
            if (keyval == Gdk.Key.Escape) {
                close ();
                return true;
            } else if (keyval == Gdk.Key.Return || keyval == Gdk.Key.KP_Enter) {
                activate_selected ();
                return true;
            } else if (keyval == Gdk.Key.Up || keyval == Gdk.Key.KP_Up) {
                move_selection (-1);
                return true;
            } else if (keyval == Gdk.Key.Down || keyval == Gdk.Key.KP_Down) {
                move_selection (1);
                return true;
            }
            return false;
        });
        entry.add_controller (key_ctrl);

        map.connect (() => {
            entry.grab_focus ();
        });

        if (prefill.length > 0) {
            entry.text = prefill;
            entry.set_position (-1);
        }
    }

    private bool commands_mode_p (string raw_query) {
        return raw_query.has_prefix (">");
    }

    private void on_search_changed () {
        string raw = entry.get_text ().strip ();
        entry.placeholder_text = commands_mode_p (raw)
            ? _("Run a command...")
            : _("Open a file by name...");

        if (debounce_id > 0) {
            GLib.Source.remove (debounce_id);
            debounce_id = 0;
        }
        debounce_id = GLib.Timeout.add (150, () => {
            debounce_id = 0;
            run_search.begin ();
            return Source.REMOVE;
        });
    }

    private async void run_search () {
        int generation = ++search_generation;

        // замеры снимаем в момент исполнения (debounce мог схлопнуть серию правок)
        string raw = entry.get_text ().strip ();
        bool commands_mode = commands_mode_p (raw);
        string query = commands_mode ? raw.substring (1).strip () : raw;

        Gee.List<SearchResult>? results = null;

        if (!commands_mode && query.length == 0) {
            // пустой запрос в файловом режиме — недавние документы (MRU),
            // как в VS Code quick open
            results = recent_files ();
        } else {
            Iide.SearchEngine engine;
            if (commands_mode) {
                if (commands_engine == null) {
                    commands_engine = new Iide.CommandsSearchEngine ();
                }
                engine = commands_engine;
            } else {
                if (files_engine == null) {
                    files_engine = new Iide.FzfSearchEngine (session);
                }
                engine = files_engine;
            }

            try {
                results = yield engine.perform_search (query, new GLib.Cancellable ());
            } catch (GLib.Error e) {
                warning ("QuickAccess search failed: %s", e.message);
                results = new Gee.ArrayList<SearchResult> ();
            }
        }

        if (generation != search_generation) {
            return; // пока дожидались — пользователь уже допечатал новый запрос
        }
        update_store (results);
    }

    private Gee.List<SearchResult> recent_files () {
        var results = new Gee.ArrayList<SearchResult> ();
        var mru = session.document_manager.get_mru_history ();

        int i = 0;
        foreach (var source_view in mru) {
            var file = GLib.File.new_for_uri (source_view.uri);
            string path = file.get_path () ?? source_view.uri;
            results.add (new SearchResult (
                path,
                path,
                -1,
                file.get_basename () ?? source_view.uri,
                null,
                null,
                1000 - (i++)
            ));
            if (results.size >= 20) {
                break;
            }
        }
        return results;
    }

    private void update_store (Gee.List<SearchResult>? results) {
        if (results == null || results.size == 0) {
            store.splice (0, store.n_items, new SearchResult[0]);
            return;
        }

        var items = new SearchResult[results.size];
        int i = 0;
        foreach (var result in results) {
            items[i++] = result;
        }
        store.splice (0, store.n_items, items);
        if (items.length > 0) {
            selection.selected = 0;
        }
    }

    private void move_selection (int delta) {
        uint count = store.n_items;
        if (count == 0) {
            return;
        }

        uint current = selection.selected;
        if (delta < 0) {
            if (current == Gtk.INVALID_LIST_POSITION || current == 0) {
                return;
            }
            selection.selected = current - 1;
        } else {
            if (current == Gtk.INVALID_LIST_POSITION) {
                selection.selected = 0;
            } else if (current + 1 < count) {
                selection.selected = current + 1;
            } else {
                return;
            }
        }
        list_view.scroll_to (selection.selected, Gtk.ListScrollFlags.NONE, null);
    }

    private void activate_selected () {
        uint index = selection.selected;
        if (index == Gtk.INVALID_LIST_POSITION || index >= store.n_items) {
            return;
        }

        var result = store.get_item (index) as SearchResult;

        if (result is CommandResult) {
            var command = (CommandResult) result;
            var action = command.action;

            // сначала закрываем палитру (modal), потом исполняем: экшены могут
            // открывать свои модалки/панели — палитра не должна остаться под ногами
            close ();
            if (action != null && command.executable) {
                action.execute ();
            }
            return;
        }

        var file = GLib.File.new_for_path (result.file_path);
        var docs = session.document_manager;

        if (result.line_number < 0) {
            docs.open_document (file, null);
        } else {
            int start_col = 0;
            int end_col = 0;
            if (result.matches != null && result.matches.size > 0) {
                start_col = result.matches[0].start;
                end_col = result.matches[0].end;
            }
            docs.open_document_with_selection (file, result.line_number, start_col, end_col, null);
        }
        close ();
    }
}
