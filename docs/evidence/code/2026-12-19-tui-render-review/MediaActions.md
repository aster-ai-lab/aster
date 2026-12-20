# Inline media mouse actions

R157 checks the seven rectangle collections in `InlineMediaHitAreas`
from the R156 source index. Paths below start in
`crates/terminal/crates/codegen/aster-pager/src/app/agent_view/`.
The full mouse path enters `../mouse.rs` and dispatches through
`media.rs` in `handle_inline_media_click`. Open targets take priority
over playback, then copy, path and diagram controls.

| Collection | Painted by | Action | Evidence at R157 |
| --- | --- | --- | --- |
| open_buttons | render.rs, draw | Open a file | All six image button cells at six sizes on the first frame. Native opener replaced. |
| copy_image_buttons | render.rs, draw | Write an image to the clipboard | All six cells at the same sizes. Separate asynchronous success and rejection runs. |
| media_areas | render.rs, draw | Open the image itself | Separate target from the open button. Direct click outstanding. |
| play_buttons | render.rs, draw | Start or restart a video | Visible only when playback is inactive. Direct click outstanding. |
| video_play_areas | render.rs, draw | Start or restart from the poster | Separate target from the playback button. Direct click outstanding. |
| filepath_areas | render.rs from scrollback/render.rs | Copy the path | tool_media_overlay_exposes_filepath_click_rect verifies placement. Direct click outstanding. |
| mermaid_buttons | media.rs, paint_diagram_affordances | Open image, copy path, copy source | Three paints_affordance_row tests verify labels, clipping and hover. mermaid_open_click_routes_to_lazy_render and mermaid_copy_source_click_copies_without_render use injected targets. |

Reproduce the repository checks with
`cargo test --locked -p aster-pager --lib -- image_buttons_use_the_current_viewport image_copy_waits_for_delivery tool_media_overlay_exposes_filepath paints_affordance_row mermaid_open_click mermaid_copy_source_click --test-threads=1`.
The R157 report adds isolated probes. The figure of 72 counts character
positions across two labels at six sizes. It does not measure coverage
of all seven collections, active playback or operating-system delivery.

## R158 follow-up

The isolated video fixture starts on frame 10 of 20 and dispatches left
button down and up through the painted rectangle. At each of 14×9, 18×9,
20×9, 24×8, 32×10, 36×12, 44×16, 80×24 and 108×36 the fixture checked
five targets.

- Both play_buttons and video_play_areas restart at frame zero.
- open_buttons preserves the frame and finished flag while opening
  either a finished or a playing video.
- media_areas reports the simulated image opener rejection.

Only 108×36 exposed filepath_areas. Clicking it reached the simulated
clipboard fallback. The other eight path cases and nine unavailable
decoder cases did not expose the requested target and received no click.
The diagram buttons still need painted-target checks. The repository
regression test is video_controls_and_install_hint_fit_narrow_cards.

## R159 follow-up

The mermaid_buttons fixture used AgentView::draw, found the bracketed
labels in the actual cells and sent handle_mouse left down/up at every
display column. The temporary probe logged the kind and source before
normal dispatch. With no session cache, Open and CopyPath report the
diagram is not ready. CopySource reached a substituted clipboard.
The 866 positions include 240 Open, 342 CopyPath and 284 CopySource
positions. This covers one or more direct actions for each of the seven
collections across R157–159. It does not cover all their states.

The retained regression mermaid_actions_follow_the_painted_row_across_resizes
exercises the first and last Open and CopyPath cells across 96, 32 and
96 columns. It checks the CopySource label without using the native clipboard.
