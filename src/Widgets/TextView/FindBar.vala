/*
*/

public class Iide.FindBar : Gtk.Box {
    // Целевой редактор меняется при смене активного (WindowEditorStatusBar.set_target).
    // unowned: бар принадлежит окну и не должен держать закрытые редакторы.
    private unowned SourceView? source_view = null;
    private Gtk.Entry search_entry;

    // Нативные поисковые структуры GtkSourceView 5.
    // Настройки ОДИН экземпляр на все редакторы (текст запроса и флаги живут
    // в них и сохраняются между сменами цели), а SearchContext — по одному
    // на буфер: пересоздаётся в set_target, старый выкупается вместе со
    // своей подсветкой.
    private GtkSource.SearchSettings search_settings;
    private GtkSource.SearchContext? search_context = null;

    // Кнопки навигации
    private Gtk.Button prev_btn;
    private Gtk.Button next_btn;

    // Кнопки настроек поиска
    private Gtk.ToggleButton case_btn;
    private Gtk.ToggleButton word_btn;

    // Сигнал, чтобы статус-бар знал, когда закрыть панель поиска по клавише Esc
    public signal void close_requested ();

    public FindBar () {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 6);
        this.add_css_class ("editor-find-bar");

        var icon_provider = SymbIconProvider.get_instance ();

        // Инициализируем нативный поисковый движок (context появится в set_target)
        this.search_settings = new GtkSource.SearchSettings ();

        // Поле ввода текста
        this.search_entry = new Gtk.Entry ();
        this.search_entry.placeholder_text = "Найти в файле...";
        this.search_entry.hexpand = true;
        this.search_entry.set_size_request (80, -1);
        this.search_entry.add_css_class ("search-entry");
        this.append (this.search_entry);

        // === ДОРАБОТКА №3: КНОПКИ НАСТРОЕК ПОИСКА ===
        // Учитывать регистр (Aa)
        this.case_btn = new Gtk.ToggleButton ();
        this.case_btn.icon_name = icon_provider.icon_name (IconID.FIND_CASE_SENSITIVE);
        this.case_btn.tooltip_text = "Case Sensitive";
        this.case_btn.add_css_class ("flat");
        this.case_btn.add_css_class ("small-menu-button");
        this.case_btn.toggled.connect (() => {
            this.search_settings.case_sensitive = this.case_btn.active;
            this.update_match_count ();
        });
        this.append (this.case_btn);

        // Слово целиком (W)
        this.word_btn = new Gtk.ToggleButton ();
        this.word_btn.icon_name = icon_provider.icon_name (IconID.FIND_WHOLE_WORD); // В Adwaita часто используется для границ текста
        this.word_btn.tooltip_text = "At Word Boundaries";
        this.word_btn.add_css_class ("flat");
        this.word_btn.add_css_class ("small-menu-button");

        this.word_btn.toggled.connect (() => {
            this.search_settings.at_word_boundaries = this.word_btn.active;
            this.update_match_count ();
        });
        this.append (this.word_btn);

        // Кнопка: Назад (Предыдущее совпадение)
        prev_btn = new Gtk.Button.from_icon_name ("go-up-symbolic");
        prev_btn.tooltip_text = "Предыдущее совпадение (Shift+Enter)";
        prev_btn.add_css_class ("flat");
        prev_btn.add_css_class ("small-menu-button");
        prev_btn.clicked.connect (this.jump_to_previous);
        this.append (prev_btn);

        // Кнопка: Вперед (Следующее совпадение)
        next_btn = new Gtk.Button.from_icon_name ("go-down-symbolic");
        next_btn.tooltip_text = "Следующее совпадение (Enter)";
        next_btn.add_css_class ("flat");
        next_btn.add_css_class ("small-menu-button");
        next_btn.clicked.connect (this.jump_to_next);
        this.append (next_btn);

        // === ОБРАБОТКА ДИНАМИЧЕСКОГО ПОИСКА ПРИ ВВОДЕ ===
        this.search_entry.changed.connect (() => {
            string text = this.search_entry.text;
            // Передаем текст в настройки, GtkSourceView мгновенно подсветит совпадения на экране!
            this.search_settings.search_text = text.length > 0 ? text : null;
            this.update_match_count ();
        });

        // Обработка клавиш Enter (Вперед) и Shift+Enter (Назад) внутри инпута
        this.search_entry.activate.connect (() => {
            this.jump_to_next ();
        });

        // Обработка Esc для закрытия панели поиска
        var key_ctrl = new Gtk.EventControllerKey ();
        key_ctrl.key_pressed.connect ((keyval, keycode, state) => {
            if (keyval == Gdk.Key.Escape) {
                this.close_requested ();
                return true;
            }
            // Перехватываем Shift+Enter внутри инпута для движения назад
            if (keyval == Gdk.Key.Return && (state & Gdk.ModifierType.SHIFT_MASK) != 0) {
                this.jump_to_previous ();
                return true;
            }
            return false;
        });
        this.search_entry.add_controller (key_ctrl);
    }

    /**
     * Смена целевого редактора: SearchContext пересоздаётся под буфер новой цели,
     * текст запроса/флаги в общих SearchSettings — подсветка на новой цели
     * включается сама, если поиск открыт.
     */
    public void set_target (SourceView ? view) {
        // Старый контекст выкупается (вместе с подсветкой старого документа);
        // его обработчик occurrences-count привязан connect_object к нему же.
        this.search_context = null;
        this.source_view = view;
        this.update_match_count ();

        if (view == null) {
            return;
        }

        var buffer = view.get_buffer () as GtkSource.Buffer;
        this.search_context = new GtkSource.SearchContext (buffer, this.search_settings);

        // Включаем автоматическую подсветку ВСЕХ найденных совпадений в коде
        this.search_context.highlight = true;

        // Подписываемся на асинхронное уведомление от движка об изменении количества совпадений
        this.search_context.notify["occurrences-count"].connect (() => {
            this.update_match_count ();
        });
    }

    /**
     * УМНЫЙ ПЕРЕХВАТ ФОКУСА И ОБНОВЛЕНИЕ КОНТЕКСТА ПОИСКА
     * @param selected_text Текст, который был выделен в редакторе в момент нажатия Ctrl+F
     */
    public void grab_search_focus (string? selected_text) {
        this.search_entry.grab_focus ();

        // Если в редакторе было валидное однострочное выделение
        if (selected_text != null && selected_text.length > 0 && !selected_text.contains ("\n")) {
            this.search_entry.text = selected_text;
        }

        this.search_entry.select_region (0, -1); // Выделяем для возможности мгновенной перезаписи
    }

    /**
     * Деактивация поиска (вызывается при закрытии бара)
     */
    public void clear_search_context () {
        this.search_settings.search_text = null; // Отключаем подсветку в коде
    }

    private void jump_to_next () {
        var view = this.source_view;
        var context = this.search_context;
        if (view == null || context == null) {
            return;
        }

        var buffer = view.get_buffer ();
        Gtk.TextIter start_search_iter;
        
        Gtk.TextIter sel_start, sel_end;
        // Если сейчас уже выделено слово, мы начинаем поиск строго С КОНЦА этого выделения.
        // Это решает проблему бесконечного залипания на первом символе текущего слова!
        if (buffer.get_selection_bounds (out sel_start, out sel_end)) {
            start_search_iter = sel_end;
        } else {
            buffer.get_iter_at_mark (out start_search_iter, buffer.get_insert ());
        }

        Gtk.TextIter match_start, match_end;
        bool wrapped;

        if (context.forward (start_search_iter, out match_start, out match_end, out wrapped)) {
            buffer.select_range (match_start, match_end);
            view.scroll_to_iter (match_start, 0.0, false, 0.5, 0.5);
        }
    }

    private void jump_to_previous () {
        var view = this.source_view;
        var context = this.search_context;
        if (view == null || context == null) {
            return;
        }

        Gtk.TextIter cursor_iter;
        var buffer = view.get_buffer ();
        buffer.get_iter_at_mark (out cursor_iter, buffer.get_insert ());

        Gtk.TextIter match_start, match_end;
        bool wrapped;

        // Нативный асинхронный поиск назад относительно курсора
        if (context.backward (cursor_iter, out match_start, out match_end, out wrapped)) {
            buffer.select_range (match_start, match_end);
            view.scroll_to_iter (match_start, 0.0, false, 0.5, 0.5);
        }
    }

    private void update_match_count () {
        var view = this.source_view;
        var context = this.search_context;

        int total = (context != null) ? context.occurrences_count : 0;
        if (total <= 0 || this.search_entry.text.length == 0 || view == null || context == null) {
            this.prev_btn.sensitive = false;
            this.next_btn.sensitive = false;
            return;
        }

        // Вычисляем, на каком по счету совпадении сейчас стоит курсор
        Gtk.TextIter cursor_iter;
        var buffer = view.get_buffer ();
        buffer.get_iter_at_mark (out cursor_iter, buffer.get_insert ());

        int current_position = context.get_occurrence_position (cursor_iter, cursor_iter);
        
        // Если get_occurrence_position вернул -1, значит мы между совпадениями, 
        // найдем позицию ближайшего следующего совпадения
        if (current_position <= 0) {
            Gtk.TextIter next_start, next_end;
            bool wrapped;
            if (context.forward (cursor_iter, out next_start, out next_end, out wrapped)) {
                current_position = context.get_occurrence_position (next_start, next_end);
            }
        }

        // Корректируем индекс для UI (get_occurrence_position возвращает 1-indexed или 0)
        int current_ui_idx = current_position > 0 ? current_position : 1;
        if (current_ui_idx > total) current_ui_idx = total;

        this.prev_btn.sensitive = true;
        this.next_btn.sensitive = true;
    }
}

