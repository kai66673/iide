/*
 * Единое окно быстрого доступа в стиле VS Code Ctrl+P (решение пользователя
 * из плана search-open-editors). Префиксы задают провайдера:
 *   (без) — файлы проекта (fzf); пустой запрос — MRU недавних документов
 *   '>'   — команды приложения (AppActionsManager, весь список при пустом)
 *   '@'   — символы ТЕКУЩЕГО редактора (Tree-sitter аутлайн)
 *   '#'   — символы workspace (LSP, движок SearchWindow как есть)
 *   ':'   — переход на строку текущего редактора (42 / 42:15 / +5 / -5)
 * Невыполнимые команды показываются затемнёнными.
 *
 * Движки переиспользуют контракт SearchEngine/SearchResult; строки рисует
 * тот же SearchResultItem, что и страницы SearchWindow. Точки входа:
 * app.fuzzy-finder (Ctrl+P, без префикса) и app.command-palette
 * (Ctrl+Shift+P, предзапол '>').
 */

// плоское modal-окно по канону попапов проекта (Gtk.Window + decorated:false +
// CSS-класс, как TabSwitcherPopup): Adw.Window здесь только добавил бы
// заголовок/CSD-кнопки палитре, которой они не нужны
public class Iide.QuickAccess : Gtk.Window {
    private weak Iide.WindowSession session;

    private Gtk.SearchEntry entry;
    private GLib.ListStore store;
    private Gtk.SingleSelection selection;
    private Gtk.ListView list_view;

    // движки живут вместе с окном; кэш файлов — общий (ProjectManager)
    private Iide.FzfSearchEngine? files_engine = null;
    private Iide.CommandsSearchEngine? commands_engine = null;
    private Iide.EditorSymbolsSearchEngine? editor_symbols_engine = null;
    private Iide.SymbolsSearchEngine? workspace_symbols_engine = null;
    private Iide.GoToLineSearchEngine? goto_line_engine = null;

    private uint debounce_id = 0;
    // отмена предыдущего запроса (LSP '#'/files может тормозить) +
    // отбраковка устаревших ответов (пересекли новый запрос)
    private GLib.Cancellable? inflight = null;
    private int search_generation = 0;

    // список целиком режем: LSP workspace/symbol на короткий запрос может
    // вернуть десятки тысяч строк
    private const int MAX_LIST = 100;

    public QuickAccess (Iide.WindowSession session, string prefill = "") {
        Object (
            transient_for: session.window,
            modal: true,
            decorated: false,   // плоский попап (канон TabSwitcherPopup)
            resizable: false
        );
        this.session = session;
        set_default_size (640, 460);
        add_css_class ("quick-access");

        var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);

        entry = new Gtk.SearchEntry () {
            hexpand = true,
            placeholder_text = _("Open a file… ('>' commands, '@' symbols, '#' workspace, ':' line)")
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
            // без сепараторов: ряды с отступом и скруглённым selected (CSS-блок
            // .quick-access) — в стиле tab-switcher, сепараторы там не нужны
            show_separators = false
        };
        var scrolled = new Gtk.ScrolledWindow () {
            vexpand = true
        };
        scrolled.set_child (list_view);
        content.append (scrolled);

        set_child (content); // у Gtk.Window нет set_content (как у Adw.Bin)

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

    // режим по первому символу запроса (ASCII-префиксы, как в VS Code);
    // ' ' — файловый режим без префикса
    private char mode_of (string raw_query) {
        if (raw_query.length == 0) {
            return ' ';
        }
        char c = raw_query[0];
        return (c == '>' || c == '@' || c == '#' || c == ':') ? c : ' ';
    }

    private string placeholder_for (char mode) {
        switch (mode) {
            case '>':
                return _("Run a command...");
            case '@':
                return _("Go to symbol in current editor...");
            case '#':
                return _("Search symbol in workspace (LSP)...");
            case ':':
                return _("Go to line: 42, 42:15, or +5 / -5 relative...");
            default:
                return _("Open a file by name...");
        }
    }

    private void on_search_changed () {
        string raw = entry.get_text ().strip ();
        entry.placeholder_text = placeholder_for (mode_of (raw));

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
        char mode = mode_of (raw);
        string query = mode == ' ' ? raw : raw.substring (1).strip ();

        // снимаем предыдущий незавершённый запрос (LSP '#', сканирование файлов);
        // саму отмену держим локалом — поле за time-out'ом yield мог сменить
        // следующий прогон, и по полю мы бы ошиблись, своя это отмена или нет
        if (inflight != null) {
            inflight.cancel ();
        }
        var my_cancel = new GLib.Cancellable ();
        inflight = my_cancel;

        Gee.List<SearchResult>? results = null;

        if (mode == ' ' && query.length == 0) {
            // пустой запрос в файловом режиме — недавние документы (MRU),
            // как в VS Code quick open
            results = recent_files ();
        } else if (mode == '#' && query.length == 0) {
            // workspace/symbol без запроса — потенциально десятки тысяч
            // позиций с серверов; просим набрать текст (порог '<3' у страниц
            // SearchWindow здесь мягче: LSP фильтрует сам, список режем MAX_LIST)
            results = new Gee.ArrayList<SearchResult> ();
        } else if (mode == ':' && query.length == 0) {
            // одному номеру строки брать неоткуда — пустой список до первой цифры
            results = new Gee.ArrayList<SearchResult> ();
        } else {
            Iide.SearchEngine engine;
            switch (mode) {
                case '>':
                    if (commands_engine == null) {
                        commands_engine = new Iide.CommandsSearchEngine ();
                    }
                    engine = commands_engine;
                    break;
                case '@':
                    if (editor_symbols_engine == null) {
                        editor_symbols_engine = new Iide.EditorSymbolsSearchEngine (session);
                    }
                    engine = editor_symbols_engine;
                    break;
                case '#':
                    if (workspace_symbols_engine == null) {
                        workspace_symbols_engine = new Iide.SymbolsSearchEngine (session);
                    }
                    engine = workspace_symbols_engine;
                    break;
                case ':':
                    if (goto_line_engine == null) {
                        goto_line_engine = new Iide.GoToLineSearchEngine (session);
                    }
                    engine = goto_line_engine;
                    break;
                default:
                    if (files_engine == null) {
                        files_engine = new Iide.FzfSearchEngine (session);
                    }
                    engine = files_engine;
                    break;
            }

            try {
                results = yield engine.perform_search (query, my_cancel);
            } catch (GLib.Error e) {
                if (!my_cancel.is_cancelled ()) {
                    warning ("QuickAccess search failed: %s", e.message);
                }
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

        // жёсткий потолок списка — см. MAX_LIST
        int n = int.min (results.size, MAX_LIST);
        var items = new SearchResult[n];
        int i = 0;
        foreach (var result in results) {
            if (i >= n) {
                break;
            }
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
