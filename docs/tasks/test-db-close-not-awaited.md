# 测试里没有等历史数据库关闭完成的写法

2026-12-29 只读检查，属于技术债 173-3。221 已用公共收尾解决，这些文件没有逐个修改，见 [221 验证记录](build221-evidence.md)。路径相对 `app/test/`。

`HistoryDb.resetInstanceForTesting()` 返回一个 Future，关闭完成后才结束。收尾时只调用、不等待，下一个用例就可能拿到正在关闭的数据库，查询时报 `database_closed`。`v120_build218_test.dart` 在门禁 `v1.20-220b` 里因此失败过一次，已修，见 [220 验证记录](build220-evidence.md)。这个函数只有测试会调用，App 不受影响。

检查方法：用脚本找出全部调用，去掉已经 `await`、作为返回值或先存下再等的，再按所在位置分类。用到这个函数的测试文件共 171 个。这是写法上的统计，不代表这些文件都会失败。

- A：在 `tearDown` 或 `addTearDown` 里开始关闭但不等，共 134 个文件、143 处。与已修的那处写法相同。
- B：收尾没有这个问题，只在 `setUp`、辅助函数或用例中间不等，共 20 个文件。`v120_build218_test.dart` 也在其中：它的 `setUp` 仍不等，但上一个用例收尾时已经关闭完成。

## 当时的建议

221 实施时改为只等待已经开始的关闭，不主动关闭。

不逐个修改，在公共的 `flutter_test_config.dart` 里给每个用例加一次收尾，等数据库关闭完成再进入下一个用例。它现在只在整个文件结束时等一次。实施前要确认：

- 等待要有上限。界面用例可能把数据库操作停在测试的假时钟里，这时关闭要等到超时。
- 全量测试的总时长变化。
- 故意检查关闭过程的用例（`history_db_reset_test.dart`、`test_temp_cleanup_test.dart`）不受影响。

## A：收尾时不等（134 个文件）

- `album_name_registry_test.dart`
- `background_download_saf_test.dart`
- `build113_event_bridge_resilience_test.dart`
- `build114_clipboard_dedupe_test.dart`
- `build137_history_ui_test.dart`
- `build138_long_press_menu_test.dart`
- `build138_scroll_to_top_test.dart`
- `build139_partial_rebuild_test.dart`
- `build173_download_tags_test.dart`
- `build174_download_tag_log_test.dart`
- `build174_tag_input_test.dart`
- `build28_history_identity_test.dart`
- `build28_history_notifications_test.dart`
- `build28_unbound_history_widget_test.dart`
- `build29_history_masonry_reorder_test.dart`
- `build29_overlay_saved_lookup_test.dart`
- `build30_failed_post_history_widget_test.dart`
- `build30_overlay_native_lookup_test.dart`
- `build30_storage_full_download_test.dart`
- `build31_backup_v2_test.dart`
- `build31_restored_failed_post_widget_test.dart`
- `build32_not_original_badge_widget_test.dart`
- `build32_restore_progress_test.dart`
- `build32_xhs_image_quality_test.dart`
- `build39_live_pair_test.dart`
- `build41_image_quality_priority_test.dart`
- `build42_retry_failure_state_test.dart`
- `c2pa_fixed_downloads_test.dart`
- `download_dedup_test.dart`
- `download_manager_test.dart`
- `drive_restore_catalog_shadow_test.dart`
- `drive_restore_dry_run_test.dart`
- `drive_restore_p2_2b_test.dart`
- `fixed_download_rebuild_test.dart`
- `gallery_locator_service_test.dart`
- `history_backfill_service_test.dart`
- `history_db_migration_test.dart`
- `history_db_test.dart`
- `history_delete_redownload_test.dart`
- `history_download_cancellation_test.dart`
- `history_file_row_repair_test.dart`
- `history_filter_bar_test.dart`
- `history_io_test.dart`
- `history_pending_card_route_test.dart`
- `history_preview_media_source_test.dart`
- `history_queue_cleanup_test.dart`
- `history_read_efficiency_test.dart`
- `live_rebuild_reproduce_test.dart`
- `p04a_transfer_pipeline_test.dart`
- `p04b_bubble_pipeline_test.dart`
- `p04b_history_parity_test.dart`
- `p04b_pre_pipeline_ownership_test.dart`
- `p04c_transfer_and_parse_test.dart`
- `p04e_batch_progress_and_locate_test.dart`
- `p05_default_and_migration_test.dart`
- `p05e_transfer_reliability_test.dart`
- `parse_entry_responsiveness_test.dart`
- `phase2_provenance_test.dart`
- `placeholder_history_test.dart`
- `preview_media_consumers_test.dart`
- `preview_open_guard_test.dart`
- `rebuild_repair_order_test.dart`
- `rebuild_scan_test.dart`
- `rebuild_sidecar_diagnostics_test.dart`
- `retry_media_resources_test.dart`
- `selected_download_history_regression_test.dart`
- `services/backup_folder_hint_test.dart`
- `services/backup_restore_ui_test.dart`
- `services/backup_service_test.dart`
- `services/gallery_locator_test.dart`
- `site_name_storage_test.dart`
- `support/scroll_position_support.dart`
- `tiktok_recent_link_test.dart`
- `user_save_restore_test.dart`
- `v1103_build47_delete_test.dart`
- `v111_batch2_simulated_failure_test.dart`
- `v111_batch2_waterfall_lazy_test.dart`
- `v111_batch3_auto_backup_race_test.dart`
- `v111_batch3_mode_state_test.dart`
- `v111_batch3_mode_switch_log_test.dart`
- `v111_batch3_network_paths_test.dart`
- `v111_batch3_simulated_failure_test.dart`
- `v111_batch4_file_status_test.dart`
- `v111_build57_recent_saved_test.dart`
- `v111_build59_history_refresh_test.dart`
- `v111_build59_item_counts_test.dart`
- `v111_creator_sort_test.dart`
- `v111_upgrade_from_v1103_test.dart`
- `v1121_download_status_consistency_test.dart`
- `v1121_live_badge_test.dart`
- `v1121_new_content_indicator_test.dart`
- `v1121_scroll_to_top_test.dart`
- `v112_build71_bubble_rounds_test.dart`
- `v112_build72_settle_active_query_test.dart`
- `v112_build73_resumable_cancel_test.dart`
- `v112_build74_single_native_task_test.dart`
- `v112_downloads_init_acceleration_test.dart`
- `v112_resumable_download_test.dart`
- `v113_pre_release_fixes_test.dart`
- `v113_trashed_hidden_media_test.dart`
- `v113_viewer_history_loop_test.dart`
- `v115_assoc_redownload_clipboard_test.dart`
- `v115_p2_0a_test.dart`
- `v115_p2_0a_wrapup_test.dart`
- `v115_p2_0b_test.dart`
- `v115_preview_hd_cache_test.dart`
- `v1161_selection_bar_schemes_test.dart`
- `v1161_selection_dev_option_test.dart`
- `v116_p3_0_test.dart`
- `v116_p3_1_fix_test.dart`
- `v116_p3_1_settle_recovery_test.dart`
- `v116_p3_1_test.dart`
- `v117_drive_tags_test.dart`
- `v117_history_search_test.dart`
- `v117_history_tags_test.dart`
- `v117_phase2_tags_test.dart`
- `v117_screenshot_test.dart`
- `v117_tag_delete_color_screenshot_test.dart`
- `v117_tag_sync_screenshot_test.dart`
- `v1191_foreign_settlement_test.dart`
- `v1191_history_recovery_test.dart`
- `v1191_history_relink_test.dart`
- `v120_build209_test.dart`
- `v120_build212_test.dart`
- `v120_build214_ui_test.dart`
- `v120_build215_test.dart`
- `v120_build216_ui_test.dart`
- `v120_build218_jump_test.dart`
- `v120_build219_queue_log_test.dart`
- `v120_build220_test.dart`
- `v120_perf_probe_test.dart`
- `v120_refresh_cost_test.dart`
- `v120_scrollbar_touch_test.dart`
- `xhs_download_cookie_v1410_test.dart`

## B：只在开头或中间不等（20 个文件）

- `ai_label_storage_test.dart`
- `build184_duration_test.dart`
- `build28_history_wal_test.dart`
- `history_db_md5_migration_test.dart`
- `history_platform_alias_test.dart`
- `history_retry_recovery_test.dart`
- `open_site_history_test.dart`
- `preview_route_reuse_test.dart`
- `provenance_spec_identity_test.dart`
- `v111_batch3_staged_photo_test.dart`
- `v111_batch4_backup_status_test.dart`
- `v111_batch4_redownload_delete_test.dart`
- `v112_build68_batch_delete_test.dart`
- `v113_build84_viewer_delete_scan_test.dart`
- `v116_p3_2_test.dart`
- `v116_p3_3_test.dart`
- `v120_build216_test.dart`
- `v120_build217_test.dart`
- `v120_build218_test.dart`
- `v120_build219_mine_page_test.dart`
