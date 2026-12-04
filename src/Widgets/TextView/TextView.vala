/*
 * textdocument.vala
 *
 * Copyright 2026 kai
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */



public class Iide.SaveDelegate : Panel.SaveDelegate {
    // unowned: делегат живёт внутри Panel-обвязки самого TextView; сильная
    // обратная ссылка на TextView замкнула бы цикл и вкладка не освобождалась бы
    private unowned Iide.TextView view;
    public SaveDelegate (Iide.TextView view) {
        Object ();
        this.view = view;

        var file = GLib.File.new_for_uri (view.uri);
        title = view.title;
        subtitle = file.get_path ();
    }

    public override bool save (GLib.Task task) {
        message ("Saving in delegate...");
        var result = view.save ();
        task.return_boolean (result);
        return result;
    }

    public override void close () {
        view.force_close ();
    }

    public override void discard () {
        view.force_close ();
    }
}

public class Iide.TextView : Panel.Widget {
    public SourceView source_view;
    private Gtk.Overlay overlay;
    private EditorOverlayLayer indent_lines_canvas;

    private GtkSource.Map source_map;
    private FontZoomer font_zoomer;
    private Iide.SettingsService settings;

    // === Кэш состояния для оконного статус-бара (WindowEditorStatusBar) ===
    // При смене активного редактора бар забирает эти значения, а живые изменения
    // редактор толкает в окно напрямую (editor_status_* методы Window).
    private Gee.List<SourceNodeItem?>? last_crumbs = null;
    private string last_position_text = "1:1";

    public class DiagStat {
        public int errors;
        public int warnings;
        public DiagStat (int errors, int warnings) {
            this.errors = errors;
            this.warnings = warnings;
        }
    }
    private Gee.HashMap<string, DiagStat> diag_stats = new Gee.HashMap<string, DiagStat> ();

    public unowned Gee.HashMap<string, DiagStat> get_diagnostics_stats () { return diag_stats; }
    public Gee.List<SourceNodeItem?>? get_last_breadcrumbs () { return last_crumbs; }
    public string get_last_position () { return last_position_text; }

    // unowned-поля для синхронизации скролла карты: замыкание на value-changed
    // не должно strong-держать гайки (ими владеют scrolledwindow и map)
    private unowned Gtk.Adjustment main_adjustment;
    private unowned Gtk.Adjustment map_adjustment;

    public WindowSession session;
    public string uri { get; private set; }

    public bool is_modified { get { return ((GtkSource.Buffer) source_view.buffer).get_modified (); } }

    public signal void buffer_saved ();

    public TextView (GLib.File file, GtkSource.Buffer buffer, WindowSession session) {
        Object ();
        this.uri = file.get_uri ();
        this.session = session;
        this.settings = Iide.SettingsService.get_instance ();

        var adw_style_manager = Adw.StyleManager.get_default ();

        var style_manager = GtkSource.StyleSchemeManager.get_default ();
        if (adw_style_manager.color_scheme == Adw.ColorScheme.FORCE_LIGHT) {
            buffer.set_style_scheme (style_manager.get_scheme ("Adwaita"));
        } else {
            buffer.set_style_scheme (style_manager.get_scheme ("Adwaita-dark"));
        }

        // ВАЖНО: лямбды valac превращает в g_signal_connect_object только когда
        // захвачен один this. Локальные buffer/style_manager/adw_style_manager
        // захватывались strong-блоком — синглтон StyleManager навечно держал бы
        // буфер закрытой вкладки. Тело вынесено в метод, лямбда ловит только this.
        adw_style_manager.notify["color-scheme"].connect (() => {
            apply_color_scheme ();
        });

        source_view = new SourceView (this.session, uri, buffer);
        source_view.bottom_margin = 400;

        // icon_name = source_view.icon_name;
        set_icon_name (ImageFactory.icon_name_for_file (file));
        font_zoomer = new FontZoomer (source_view);

        // Connect to settings changes to apply to all open documents
        settings.editor_setting_changed.connect ((key) => {
            switch (key) {
                case "editor-font-size":
                    font_zoomer.set_zoom_level (settings.editor_font_size);
                    break;
                case "show-minimap":
                    toggle_minimap_visible (settings.show_minimap);
                    break;
            }
        });

        source_map = new GtkSource.Map ();
        // source_map.set_view (source_view);
        source_map.add_css_class ("textview-map");
        source_map.visible = settings.show_minimap;

        font_zoomer.zoom_changed.connect ((level) => {
            source_view.line_numbers_gutter.update_initial_width (
                this.source_view.buffer.get_line_count().to_string ().length,
                FontSizeHelper.get_size_for_zoom_level (settings.editor_font_size)
            );
            source_view.mark_renderer.set_icons_size (FontSizeHelper.get_size_for_zoom_level (level));
            source_view.folding_gutter.set_icons_size (FontSizeHelper.get_size_for_zoom_level (level));
        });

        var scroll = new Gtk.ScrolledWindow ();
        scroll.hexpand = true;
        scroll.vexpand = true;

        scroll.set_child (source_view);

        // Чтобы миникарта понимала масштаб и положение,
        // она должна использовать тот же VAdjustment, что и ScrolledWindow редактора.
        source_map.set_view (source_view);

        // 3. Убедитесь, что миникарта не пытается скроллиться сама по себе
        source_map.vexpand = true;

        this.overlay = new Gtk.Overlay ();
        this.overlay.set_child (scroll);
        this.indent_lines_canvas = new EditorOverlayLayer (this.source_view);
        this.overlay.add_overlay (this.indent_lines_canvas);
        this.source_view.set_overlay (this.indent_lines_canvas);

        var subbox = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        subbox.homogeneous = false;
        subbox.append (this.overlay);
        subbox.append (source_map);

        var font_map = Pango.CairoFontMap.get_default ();
        source_map.set_font_map (font_map);

        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);

        box.append (subbox);
        // Строка статуса у каждой вкладки отсюда перенесена в статус-бар окна
        // (WindowEditorStatusBar) — здесь её больше нет.

        child = box;

        title = file.get_basename ();

        save_delegate = new Iide.SaveDelegate (this);
        modified = false;

        // Привязка save через собственный сигнал: раньше DocumentManager вешал
        // на buffer_saved лямбду с strong-захватом panel_widget — TextView
        // держал сам себя через собственный сигнал и не умирал никогда.
        buffer_saved.connect (() => {
            source_view.lsp_document_client?.save_document ();
        });

        buffer.modified_changed.connect_after (() => {
            // обращаемся к буферу через поле source_view, а не через локальный
            // параметр buffer: тогда лямбда захватывает только this и valac
            // ставит connect_object (weak + авто-отключение)
            modified = ((GtkSource.Buffer) source_view.buffer).get_modified ();
        });
        buffer.notify["cursor-position"].connect (() => {
            var src_buffer = (GtkSource.Buffer) source_view.buffer;
            Gtk.TextIter insert, selection;
            src_buffer.get_selection_bounds (out insert, out selection);

            // 1. Обновляем позицию
            int line = insert.get_line ();
            int col = insert.get_line_index (); // Используем байтовый индекс для честности
            int sel_len = insert.get_offset () - selection.get_offset ();

            // Кэш + прямой толчок в окно: строку статуса рисует оконный бар,
            // формат прежний (см. старый EditorStatusBar.update_position)
            if (sel_len > 0) {
                last_position_text = "%d:%d (%d selected)".printf (line + 1, col + 1, sel_len);
            } else {
                last_position_text = "%d:%d".printf (line + 1, col + 1);
            }
            session.window?.editor_status_position (this);
        });

        // Режим вставки (Insert/Overwrite)
        source_view.notify["overwrite"].connect (() => {
            session.window?.editor_status_overwrite (this);
        });

        // Крошки: кэш + толчок в окно — за активным редактором следит оконный бар
        source_view.breadcrumbs_changed.connect ((crumbs) => {
            last_crumbs = crumbs;
            session.window?.editor_status_crumbs (this, crumbs);
        });

        // Фокус в этот редактор → окно назначает его целью статус-бара
        var focus_ctrl = new Gtk.EventControllerFocus ();
        focus_ctrl.enter.connect (() => {
            session.window?.on_editor_focus_in (this);
        });
        this.add_controller (focus_ctrl);

        // Закрытие вкладки: окно сбросит/переназначит цель статус-бара
        this.destroy.connect (() => {
            session.window?.on_editor_destroyed (this);
        });

        this.main_adjustment = scroll.get_vadjustment ();
        this.map_adjustment = source_map.get_vadjustment ();

        // 1. Связываем только ЗНАЧЕНИЕ (позицию), но не масштаб
        // Мы используем формулу пропорции, чтобы слайдер стоял там, где нужно
        // (поля unowned + единственный capture=this → weak-привязка)
        main_adjustment.value_changed.connect (() => {
            var map_adj = this.map_adjustment;
            // Рассчитываем процент прокрутки
            double main_range = this.main_adjustment.upper - this.main_adjustment.page_size;
            double map_range = map_adj.upper - map_adj.page_size;

            // Проверяем, что нам есть куда скроллить в основном вьювере
            if (main_range > 0) {
                // 1. Рассчитываем процент прокрутки (от 0.0 до 1.0)
                double percentage = this.main_adjustment.value / main_range;

                // 2. Рассчитываем целевое значение для миникарты
                double target_value = percentage * map_range;

                // 3. Применяем значение с ограничением (clamp),
                // чтобы избежать вылетов за границы при резком ресайзе
                map_adj.set_value (target_value.clamp (0, map_range));
            } else {
                // Если текст целиком влезает в экран, сбрасываем карту в начало
                map_adj.set_value (0);
            }
        });

        // Обработка Esc для скрытия панели поиска:
        var esc_key_ctrl = new Gtk.EventControllerKey ();

        // ВАЖНО: Используем фазу CAPTURE, чтобы перехватить Esc до того, 
        // как текстовый буфер попытается обработать его как-то по-своему.
        esc_key_ctrl.set_propagation_phase (Gtk.PropagationPhase.CAPTURE);

        esc_key_ctrl.key_pressed.connect ((keyval, keycode, state) => {
            if (keyval == Gdk.Key.Escape) {
                // Поиск теперь один на окно (WindowEditorStatusBar): просим окно
                // закрыть поиск, только если его цель — этот редактор.
                // Возвращаем true, останавливая дальнейшее распространение Esc в GTK
                if (session.window?.close_editor_find (this) == true) {
                    return true;
                }
            }
            return false; // Все остальные клавиши пропускаем дальше свободно
        });

        this.add_controller (esc_key_ctrl);
    }

    // Применение светлой/тёмной схемы стиля к буферу вкладки.
    private void apply_color_scheme () {
        var style_manager = GtkSource.StyleSchemeManager.get_default ();
        var src_buffer = (GtkSource.Buffer) source_view.buffer;
        if (Adw.StyleManager.get_default ().color_scheme == Adw.ColorScheme.FORCE_LIGHT) {
            src_buffer.set_style_scheme (style_manager.get_scheme ("Adwaita"));
        } else {
            src_buffer.set_style_scheme (style_manager.get_scheme ("Adwaita-dark"));
        }
    }

    public void show_search_bar () {
        // Поиск переехал в статус-бар окна — открываем его с этим редактором в качестве цели
        session.window?.open_editor_find (this);
    }

    public override void size_allocate (int width, int height, int baseline) {
        base.size_allocate (width, height, baseline);
        source_map.visible = settings.show_minimap && width >= 600;
    }

    public void toggle_minimap_visible (bool visible) {
        source_map.visible = visible;
    }

    public void view_grab_focus () {
        source_view.grab_focus ();
    }

    public bool save () {
        try {
            var text = source_view.buffer.text;
            var file = GLib.File.new_for_uri (uri);
            file.replace_contents (text.data, null, false, GLib.FileCreateFlags.NONE, null);
            ((GtkSource.Buffer) source_view.buffer).set_modified (false);
            buffer_saved ();
            foreach (var mark_service in this.session.get_mark_services()) {
                mark_service.update_buffer_marks (this.uri, this.source_view.buffer);
            }
            return true;
        } catch (Error e) {
            critical (e.message);
            return false;
        }
    }

    public void update_diagnostics (string server_name, Gee.ArrayList<LspDiagnosticPair?> diagnostics) {
        var text_buffer = (Gtk.TextBuffer) source_view.buffer;

        text_buffer.begin_user_action ();

        LspDiagnosticsMark.clear_mark_attributes (server_name, source_view);

        int line_count = text_buffer.get_line_count ();

        int lsp_error_count = 0;
        int lsp_warning_count = 0;

        if (diagnostics.size > 0) {
            var new_marks = new Gee.ArrayList<LspDiagnosticsMark> ();
            foreach (var diag in diagnostics) {
                if (diag.diagnostic.start_line >= line_count) {
                    continue;
                }

                Gtk.TextIter start_iter;
                text_buffer.get_iter_at_line (out start_iter, diag.diagnostic.start_line);

                var mark = new LspDiagnosticsMark.from_lsp_diagnostic (diag.diagnostic, diag.raw_json);
                text_buffer.add_mark (mark, start_iter); // Добавляем в буфер вручную
                new_marks.add (mark);

                switch (diag.diagnostic.severity) {
                case 1:
                    lsp_error_count++;
                    break;
                case 2: case 3: case 4:
                    lsp_warning_count++;
                    break;
                }
            }

            if (new_marks.size > 0) {
                source_view.lsp_marks.set (server_name, new_marks);
            }
        }

        text_buffer.end_user_action ();

        // Кэш статистики по серверам + толчок в окно: при ретаргете бара на этот
        // редактор счётчики будут восстановлены из diag_stats
        diag_stats.set (server_name, new DiagStat (lsp_error_count, lsp_warning_count));
        session.window?.editor_status_diagnostics (this);
    }

    public void select_and_scroll (int line, int start_col, int end_col, bool is_new) {
        source_view.select_and_scroll (line, start_col, end_col, is_new);
    }
    
    public void toggle_mark_on_current_line (TextLineMarkService mark_service) {
        this.source_view.toggle_mark_on_current_line (mark_service);

        // Если документ не модифицирован (сохранен), обновляем все закладки документа
        if (!this.is_modified) {
            mark_service.update_buffer_marks (this.uri, this.source_view.buffer);
        }
    }
}