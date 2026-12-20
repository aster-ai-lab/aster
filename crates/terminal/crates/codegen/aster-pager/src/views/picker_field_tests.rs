use super::*;

#[test]
fn expanded_field_measurement_matches_wrapped_rows_and_keeps_the_last_value_visible() {
    let _theme = crate::theme::cache::pin_theme();
    let fields = [
        PickerField {
            label: "status",
            value: "update available",
        },
        PickerField {
            label: "说明",
            value: "one two three four five six seven eight",
        },
        PickerField {
            label: "",
            value: "loading data from a second provider",
        },
        PickerField {
            label: "版本",
            value: "完成",
        },
    ];
    let row = PickerRow {
        label: "plug-a",
        right_label: "",
        selected: false,
        expanded: true,
        fields: &fields,
        description_lines: &[],
        summary_lines: &[],
        dimmed: false,
        indent: 1,
        badge: "",
        badge_color: None,
        collapsible: false,
        underline_last_desc: false,
    };
    for width in [32, 17, 18, 20, 24, 28, 36, 42, 60, 108] {
        let area = Rect::new(2, 1, width, 128);
        let mut buf = Buffer::empty(area);
        let height = compute_row_height(&row, width);
        let rendered = render_picker_row(
            &mut buf,
            area.x,
            area.y,
            width,
            &Theme::current(),
            &row,
            false,
            None,
            area.height,
        );
        assert_eq!(height, usize::from(rendered.rows), "width {width}");
        let line = |y| {
            (area.x..area.right())
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>()
        };
        let last = area.y + rendered.rows - 1;
        let first = (area.x..area.right())
            .find(|&x| buf[(x, last)].symbol() == "完")
            .expect("last field");
        assert!(first + 4 <= area.right());
        assert_eq!(buf[(first + 2, last)].symbol(), "成", "width {width}");
        if width == 32 {
            assert!(line(area.y + 1).contains("update available"));
        }
    }
}
