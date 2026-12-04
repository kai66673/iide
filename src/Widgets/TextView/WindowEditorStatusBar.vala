/*
 * Статус-бар главного окна: бывшие части per-editor EditorStatusBar
 * (крошки, поиск, счётчики диагностики, INS/OVR, позиция),
 * синхронизируемые с активным (в фокусе) редактором.
 * Целевой TextView назначает окно (Window.on_editor_focus_in / hook frame'ов);
 * этот виджет не владеет редакторами — все back-link'и weak/unowned.
*/

public class Iide.WindowEditorStatusBar : Gtk.Box {
    private unowned Iide.Window window;

    // Текущий целевой редактор. weak: бар живёт всю жизнь окна,
    // strong-поле удерживало бы закрытые вкладки (см. срез утечек 26.11).
    private weak Iide.TextView? target = null;

    private Gtk.Stack left_stack;
    private BreadcrumbsBar breadcrumbs_bar;
    private unowned Gtk.ScrolledWindow breadcrumbs_scroll;
    private FindBar find_bar;
    private DiagnosticsBar diagnostics_bar;
    private Gtk.Button mode_btn;
    private Gtk.Label mode_label;
    private Gtk.Label pos_label;

    public weak Iide.TextView ? active_view { get { return target; } }

    public bool is_find_open { get { return left_stack.get_visible_child_name () == "find"; } }

    public WindowEditorStatusBar (Iide.Window window) {
        Object (orientation: Gtk.Orientation.HORIZONTAL, spacing: 12);
        this.window = window;
        this.hexpand = true;
        this.add_css_class ("editor-status-bar");

        // === Левая часть: крошки (в скролле) ↔ поиск, как в старом per-editor стеке ===
        breadcrumbs_bar = new BreadcrumbsBar ();
        breadcrumbs_bar.hexpand = true;

        var scroll = new Gtk.ScrolledWindow ();
        breadcrumbs_scroll = scroll;
        scroll.set_child (breadcrumbs_bar);
        scroll.hscrollbar_policy = Gtk.PolicyType.EXTERNAL;
        scroll.vscrollbar_policy = Gtk.PolicyType.NEVER;
        scroll.halign = Gtk.Align.FILL;
        scroll.valign = Gtk.Align.CENTER;
        scroll.hexpand = true;

        find_bar = new FindBar ();
        find_bar.close_requested.connect (() => {
            hide_find ();
        });

        left_stack = new Gtk.Stack ();
        left_stack.transition_type = Gtk.StackTransitionType.SLIDE_LEFT_RIGHT;
        left_stack.transition_duration = 200;
        left_stack.add_named (scroll, "breadcrumbs");
        left_stack.add_named (find_bar, "find");
        left_stack.hexpand = true;
        this.append (left_stack);

        // === Правая часть: диагностика, режим, позиция ===
        diagnostics_bar = new DiagnosticsBar ();
        diagnostics_bar.width_request = 64;

        mode_label = new Gtk.Label ("INS");
        mode_label.add_css_class ("dim-label");
        mode_label.height_request = 24;
        mode_label.width_request = 24;
        mode_btn = new Gtk.Button () { child = mode_label };
        mode_btn.add_css_class ("flat");
        mode_btn.tooltip_text = _("Toggle Insert/Overwrite (Insert key works in the focused editor)");
        mode_btn.clicked.connect (() => {
            var sv = target ? .source_view;
            if (sv != null) {
                sv.overwrite = !sv.overwrite;
            }
        });

        pos_label = new Gtk.Label ("1:1");
        pos_label.width_request = 64;
        pos_label.height_request = 24;

        var info_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 12);
        info_box.append (diagnostics_bar);
        info_box.append (mode_btn);
        info_box.append (pos_label);
        this.append (info_box);

        clear_target ();
    }

    // Назначение цели — единственный вход для смены «кто в баре»
    public void set_target (Iide.TextView ? tv) {
        if (tv == target) {
            return;
        }
        target = tv;

        if (tv == null) {
            clear_target ();
            return;
        }

        // Путь пересобирается при каждой смене цели — после смены проекта
        // крошки оказываются относительными нового корня (per-editor-версия
        // считала один раз при открытии вкладки).
        breadcrumbs_bar.update_file_path (
            tv.source_view,
            GLib.File.new_for_uri (tv.uri),
            tv.session.current_project_root
        );
        breadcrumbs_bar.update_breadcrumbs (tv.source_view, tv.get_last_breadcrumbs ());
        scroll_crumbs_to_end ();

        pos_label.label = tv.get_last_position ();
        mode_label.label = tv.source_view.overwrite ? "OVR" : "INS";

        diagnostics_bar.set_target (tv.source_view);
        replay_diagnostics (tv);

        // Поисковые настройки/текст запроса общие на все редакторы:
        // контекст пересоздаётся под буфер новой цели и подсветку подхватывает сам.
        find_bar.set_target (tv.source_view);
    }

    // === Точки обновления из целевого редактора (окно фильтрует по active) ===

    public void show_crumbs (Gee.List<SourceNodeItem?> crumbs) {
        if (target != null) {
            breadcrumbs_bar.update_breadcrumbs (target.source_view, crumbs);
            scroll_crumbs_to_end ();
        }
    }

    public void show_position (string text) {
        pos_label.label = text;
    }

    public void show_mode (bool overwrite) {
        mode_label.label = overwrite ? "OVR" : "INS";
    }

    public void replay_diagnostics (Iide.TextView tv) {
        diagnostics_bar.reset_diagnostics ();
        foreach (var entry in tv.get_diagnostics_stats ().entries) {
            diagnostics_bar.update_diagnostics (entry.key, entry.value.errors, entry.value.warnings);
        }
    }

    // Цель закрыта (закрытие вкладки): синхронно чистим бар, окно потом
    // переназначит цель через set_target на новый активный редактор
    public void clear_if (Iide.TextView ? tv) {
        if (target != tv) {
            return;
        }
        if (is_find_open) {
            find_bar.clear_search_context ();
            left_stack.set_visible_child_name ("breadcrumbs");
        }
        target = null;
        clear_target ();
    }

    // === Поиск: один FindBar на все редакторы, таргетится на активный ===

    public void show_find (Iide.TextView tv) {
        set_target (tv);

        string? selected_text = null;
        Gtk.TextIter start, end;
        // Выделение читается ДО переключения стека и ухода фокуса в инпут
        if (tv.source_view.get_buffer ().get_selection_bounds (out start, out end)) {
            selected_text = tv.source_view.get_buffer ().get_text (start, end, true);
        }

        left_stack.set_visible_child_name ("find");
        find_bar.grab_search_focus (selected_text);
    }

    public void hide_find () {
        find_bar.clear_search_context ();
        left_stack.set_visible_child_name ("breadcrumbs");
        target ? .view_grab_focus (); // фокус возвращаем в текущий целевой редактор
    }

    private void clear_target () {
        breadcrumbs_bar.clear_all ();
        pos_label.label = "1:1";
        mode_label.label = "INS";
        diagnostics_bar.set_target (null);
        diagnostics_bar.reset_diagnostics ();
        find_bar.set_target (null);
    }

    // Докрутка видимой области крошек к имени текущего метода (как в старом баре):
    // только через Idle — после пересборки сегментов layout ещё не случился
    // и hadjustment показал бы старые размеры
    private void scroll_crumbs_to_end () {
        Idle.add (() => {
            var adj = breadcrumbs_scroll.get_hadjustment ();
            if (adj != null) {
                double max_val = adj.get_upper () - adj.get_page_size ();
                if (max_val > 0) {
                    adj.set_value (max_val);
                }
            }
            return Source.REMOVE;
        });
    }
}
