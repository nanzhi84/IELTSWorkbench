import Foundation
import IELTSData
import os
import WebKit

public enum KoolearnPurifier {
    private static let logger = ObsLog.logger(category: "KoolearnPurifier")
    private static let styleElementId = "ielts-wb-pure-style"

    public static let focusCSS: String = #"""
html.ielts-wb-pure #meiqia-sdk, html.ielts-wb-pure #jg-plus-helping-2, html.ielts-wb-pure :is([id^="MEIQIA"], [class*="meiqia"], [class*="easemob"], .jp-kefu-btn, [class*="style_consult__"], [class*="style_go-top__"], [data-ielts-wb-clutter="1"]) { display: none !important; visibility: hidden !important; pointer-events: none !important; animation: none !important; transition: none !important; }
html.ielts-wb-pure #footer,
html.ielts-wb-pure #footer[class*="style_footer-warp__"], html.ielts-wb-pure :is([class*="style_header-wrap__"], [class*="style_head-warp__"], .ant-breadcrumb, [class*="style_breadcrumb__"], [class*="style_breadcrumb-ielts__"], [class*="style_breadcrumb-greAi__"], [class*="style_breadcrumb-newToefl__"], [class*="Breadcrumb"], [class*="style_hot-course-wrap__"], [class*="style_teacher-wrap__"], [class*="style_learn-community-wrap__"], [class*="style_activity-camp-wrap__"], [class*="style_public-course-wrap__"], [class*="style_xdf__"], [class*="style_honor__"], .swiper[class*="style_banner__"], [class*="style_tips-for-high-grades__"], [class*="List_banner__"], [class*="List_sider__"], [class*="List_wechat-qrcode__"], [class*="List_speak-box__"], [class*="Question_speaking__"], [class*="Result_pop-card__"], [class*="Result_free-modal__"], [class*="style_nav-item-tip__"], [class*="style_tag-icon__"], [class*="style_new-tag__"], [class*="style_hot-tag__"], [class*="style_badge__"], [class*="style_ui-question-type-nav-item-indicator__"], [class*="style_head-border__"], [class*="style_head-border-vip__"], [class*="style_question-item-border__"], [class*="style_question-item-opacity__"], [class*="style_table-jump__"] span, [class*="List_test-title__"] em), html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > .result-left[data-ielts-wb-empty-left="1"], html.ielts-wb-pure [class*="List_test-title__"]::before, html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > div::after { display: none !important; }
html.ielts-wb-pure [class*="style_home-wrapper__"] :is([class*="style_banner-wrap__"], [class*="style_banner-wrap-zj__"], [class*="style_nav-btn__"], [class*="style_pop-up__"]), html.ielts-wb-pure :is([class*="style_filter-box__"], [class*="style_home-wrapper-right__"], [class*="style_right-advert__"], [class*="style_advert-carousel__"], [class*="style_advert__"], .home-wrapper-right-bottom, [class*="style_test-tool__"], [class*="style_test-tool-card__"], [class*="style_test-tool-pop__"], .test-tool-card-ielts, .test-tool-card-ielts_mini_program) { display: none !important; animation: none !important; transition: none !important; }
html.ielts-wb-pure :is([class*="style_vip-label__"], [class*="style_vip-label-style__"], .vip-equity, [class*="style_vip-bg__"], [class*="style_vip-card__"], [class*="style_vip-create__"], [class*="style_vip-mark__"], [class*="style_vip-wrap__"], [class*="style_vip-equity"], [class*="style_vip-title__"], [class*="style_vip-btn__"], [class*="style_vip-endTime__"], [class*="style_card-list__"], [class*="style_analysis-btn__"], [class*="style_high-score__"], [class*="style_high-score-vip__"], [class*="style_no-high-score__"], [class*="style_teacher__"], [class*="style_isTeacher-vip__"], [class*="style_real-subject__"], [class*="style_subject-vip__"], [class*="style_record-wrap-bg__"], [class*="style_result-wrap-bg__"], [class*="style_analysis-title-vip__"], [class*="style_analysis-title-vip-noauthority__"], [class*="style_analysis-con-vip__"], [class*="style_audio-warp-vip__"], [class*="style_isTeacherVip__"], [class*="style_Operate-vip__"], [class*="style_buyVipPop__"], [class*="VipExpireTip_"], [class*="VipQuickBuyModal_"], [class*="WriteScoreTextView_"], [class*="WriteScoreModal_"], [class*="UserCorrectTicketsModal_"], [class*="CorrectModalWrap_"], [class*="AiCorrectGuideModal_"], [class*="TeacherCorrectGuideModal_"], [class*="AiPurchase_"], [class*="TeacherPurchase_"], [class*="AiIntro_"], [class*="SubmitPanel_"], [class*="WritingButton_pop-card__"], [class*="WritingButton_btn-start__"], [class*="WritingButton_btn-ai-correcting__"], [class*="WritingButton_btn-ai-failed__"], [class*="WritingButton_btn-teacher-correcting__"], [class*="WritingButton_btn-buy__"], [class*="WritingButton_count-badge__"], [class*="WritingButton_writing-analysis__"], [class*="WritingButton_loading-bg__"], [class*="Question_pigai-tips__"], [class*="style_writing-btn__"][class*="style_isAiCorrect__"], [class*="style_correct-btn-wrap__"], [class*="style_correctBtn__"], [class*="style_remaining__"], [class*="style_correct-fail__"], a[href*="/ielts/vip"], a[href*="vip.koolearn"], a[href*="/ielts/write/score"], a[href*="aiWritingCorrect"], a[href*="aiCorrect"], [class*="style_sider-app-qrcode__"], [class*="style_speak-sider__"], [class*="style_write-sider__"], [class*="style_sider__"], [class*="style_top-bar__"] [class*="style_download__"], [class*="style_dictionary__"], [class*="style_dictionary-pop__"], [class*="style_dictionary-pop__"] [class*="style_search__"], [class*="style_dictionary-right__"], [class*="style_isDictionaryTop__"], [class*="style_dictionary-btn__"], [class*="style_dict-"], [class*="style_collect-sentence"], [class*="style_sentence-collect"], [class*="style_collect-btn__"], [class*="style_star-icon__"], [class*="collectSentence"], .style_control__R6Au8, .style_mask__JizDr, .style_note__8_QYk, .style_mask__rrg9H, .style_control__pDWPw, .style_mask__vbtAu), html.ielts-wb-pure [class*="style_write__"] [class*="style_title-action__"], html.ielts-wb-pure [class*="Result_wrap__"]:not([class*="Result_paper-wrap__"]) [class*="Result_writing-btn__"]:not([class*="Result_teacher__"]) [class*="Result_btn-left__"], html.ielts-wb-pure [class*="lyric"] :is([class*="collect"], [class*="star-btn"], [class*="star-icon"], [class*="shoucang"]), html.ielts-wb-pure :is([class*="style_full-lyric-wrap__"], [class*="style_simple-lyric-wrap__"]) [class*="style_operate__"] [class*="style_collect"], html.ielts-wb-pure body > div:not(#__next):not(.dxlogin-root):not([class*="geetest"]) > :is([class*="style_control__"], [class*="style_note__"], [class*="style_mask__"]) { display: none !important; visibility: hidden !important; pointer-events: none !important; }
html.ielts-wb-pure { color-scheme: light; --ink: #181818; --ink-2: #6A6A6A; --canvas: #FFFFFF; --surface: #F5F5F7; --fill-hover: rgba(24, 24, 24, 0.04); --fill-selected: rgba(24, 24, 24, 0.06); --fill-pressed: rgba(24, 24, 24, 0.08); --hairline: #E8E8ED; --floating-hairline: rgba(24, 24, 24, 0.08); --chart-muted: #D2D2D7; --accent: #0071E3; --accent-hover: color-mix(in srgb, var(--accent) 90%, var(--ink)); --accent-tint: rgba(0, 113, 227, 0.08); --accent-tint-opaque: color-mix(in oklab, var(--accent) 10%, var(--canvas)); --accent-highlight: rgba(0, 113, 227, 0.15); --page-w-narrow: min(960px, calc(100% - 48px)); --page-w-wide: min(1160px, calc(100% - 48px)); --wb-chevron-down: url("data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A//www.w3.org/2000/svg%27%20viewBox%3D%270%200%2016%2016%27%20fill%3D%27none%27%3E%3Cpath%20d%3D%27M4%204L8%208L12%204M4%208.5L8%2012.5L12%208.5%27%20stroke%3D%27black%27%20stroke-width%3D%271.5%27%20stroke-linecap%3D%27round%27%20stroke-linejoin%3D%27round%27/%3E%3C/svg%3E") center / contain no-repeat; --wb-chevron-up: url("data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A//www.w3.org/2000/svg%27%20viewBox%3D%270%200%2016%2016%27%20fill%3D%27none%27%3E%3Cpath%20d%3D%27M4%207.5L8%203.5L12%207.5M4%2012L8%208L12%2012%27%20stroke%3D%27black%27%20stroke-width%3D%271.5%27%20stroke-linecap%3D%27round%27%20stroke-linejoin%3D%27round%27/%3E%3C/svg%3E") center / contain no-repeat; --wb-mic-icon: url("data:image/svg+xml,%3Csvg%20xmlns%3D%27http%3A//www.w3.org/2000/svg%27%20viewBox%3D%270%200%2024%2024%27%20fill%3D%27none%27%3E%3Crect%20x%3D%279%27%20y%3D%273%27%20width%3D%276%27%20height%3D%2711%27%20rx%3D%273%27%20stroke%3D%27black%27%20stroke-width%3D%271.8%27/%3E%3Cpath%20d%3D%27M6%2011a6%206%200%200%200%2012%200M12%2017v4M9%2021h6%27%20stroke%3D%27black%27%20stroke-width%3D%271.8%27%20stroke-linecap%3D%27round%27/%3E%3C/svg%3E") center / contain no-repeat; }
html.ielts-wb-pure, html.ielts-wb-pure body, html.ielts-wb-pure #__next { background: var(--canvas) !important; color: var(--ink) !important; }
html.ielts-wb-pure, html.ielts-wb-pure :is(body, #__next, button, input, select, textarea) { font-family: "Geist", -apple-system, "PingFang SC", "Helvetica Neue", sans-serif !important; }
html.ielts-wb-pure #__next > [class*="style_content-wrap__"] { min-height: 100vh !important; background: var(--canvas) !important; }
html.ielts-wb-pure #__next > [class*="style_content-wrap__"][class*="style_home-content__"] { margin-top: 0 !important; }
html.ielts-wb-pure .collect-word { color: inherit !important; }
html.ielts-wb-pure .ant-pagination-item { border-color: var(--hairline) !important; border-radius: 8px !important; background: var(--canvas) !important; }
html.ielts-wb-pure .ant-pagination-item a { color: var(--ink) !important; font-variant-numeric: tabular-nums !important; }
html.ielts-wb-pure .ant-pagination-item:hover { border-color: var(--hairline) !important; background: var(--fill-hover) !important; }
html.ielts-wb-pure .ant-pagination-item-active, html.ielts-wb-pure .ant-pagination-item-active:hover, html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_recording__"] [class*="style_record-pause__"], html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_footer__"] :is([class*="style_review-active__"] b, [class*="style_questionNo__"]:hover) { background: var(--accent) !important; border-color: var(--accent) !important; }
html.ielts-wb-pure .ant-pagination-item-active a, html.ielts-wb-pure .ant-pagination-item-active:hover a { color: #FFFFFF !important; }
html.ielts-wb-pure :is(.ant-pagination-prev, .ant-pagination-next) .ant-pagination-item-link, html.ielts-wb-pure :is([class*="style_spead__"], [class*="style_time-line__"] [class*="style_time__"]) { border-color: var(--hairline) !important; border-radius: 8px !important; color: var(--ink-2) !important; }
html.ielts-wb-pure :is(.ant-pagination-prev, .ant-pagination-next):hover .ant-pagination-item-link, html.ielts-wb-pure :is([class*="style_modal-button__"]:hover, [class*="style_spead__"]:hover) { border-color: var(--hairline) !important; background: var(--fill-hover) !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_home-wrapper__"], html.ielts-wb-pure [class*="List_wrapper__"] { width: var(--page-w-narrow) !important; max-width: 960px !important; min-width: 0 !important; margin: 0 auto !important; padding-top: 24px !important; padding-bottom: 48px !important; background: var(--canvas) !important; }
html.ielts-wb-pure [class*="List_wrapper__"] { display: block !important; }
html.ielts-wb-pure :is([class*="style_home-wrapper-content__"], [class*="style_speak-wrap__"]) { display: block !important; width: 100% !important; }
html.ielts-wb-pure [class*="style_home-wrapper-left__"] { width: 100% !important; margin-right: 0 !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] { display: flex !important; align-items: center !important; gap: 8px !important; box-sizing: border-box !important; width: 100% !important; background: var(--canvas) !important; padding: 0 0 24px 0 !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"] { flex: 1 !important; width: auto !important; height: 40px !important; margin-right: 0 !important; border-radius: 8px !important; background: transparent !important; border: none !important; box-shadow: none !important; transition: background-color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"]:hover, html.ielts-wb-pure [class*="List_test-box__"] [class*="List_item__"]:hover { background: var(--fill-hover) !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"] [class*="style_ui-question-type-nav-item-text__"] { font-size: 14px !important; font-weight: 400 !important; color: var(--ink-2) !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"][class*="style_active__"], html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"][class*="style_active__"]:hover { background: var(--surface) !important; border: none !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"][class*="style_active__"] [class*="style_ui-question-type-nav-item-text__"] { color: var(--ink) !important; font-weight: 500 !important; }
html.ielts-wb-pure :is([class*="style_practice-list__"], [class*="style_write-main__"], [class*="style_speak-main__"] > div, [class*="style_content-area__"] :is([class*="style_content__"], [class*="style_content-wrap__"]), [class*="style_base-info-bar__"]) { background: var(--canvas) !important; box-shadow: none !important; border: none !important; border-radius: 0 !important; }
html.ielts-wb-pure :is([class*="style_practice-list__"], [class*="style_write-main__"], [class*="style_speak-main__"] > div) { overflow: visible !important; }
html.ielts-wb-pure [class*="style_practice-list__"] { width: 100% !important; min-height: 0 !important; }
html.ielts-wb-pure [class*="style_practice-list__"] [class*="style_nav__"], html.ielts-wb-pure :is([class*="style_container-search-listen__"], [class*="style_container-search-read__"], [class*="style_container-search-write__"], [class*="style_container-search-speak__"]) { background: var(--canvas) !important; box-shadow: none !important; clip-path: none !important; border-radius: 0 !important; border: none !important; padding-left: 0 !important; padding-right: 0 !important; }
html.ielts-wb-pure [class*="style_practice-list__"] [class*="style_nav__"] { border-bottom: 1px solid var(--hairline) !important; padding-bottom: 0 !important; overflow: visible !important; }
html.ielts-wb-pure [class*="style_practice-list__"] [class*="style_nav__"] [class*="style_nav-item-border__"], html.ielts-wb-pure [class*="style_answer-frame__"] [class*="style_answer-frame-nav__"][class*="style_active__"] a::after, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report-tab__"] span[class*="Result_active__"]::after { background: var(--accent) !important; height: 2px !important; }
html.ielts-wb-pure :is([class*="style_container-search-listen__"], [class*="style_container-search-read__"], [class*="style_container-search-write__"], [class*="style_container-search-speak__"]) { padding-bottom: 16px !important; }
html.ielts-wb-pure :is([class*="style_ui-label-search__"], [class*="List_menus__"], [class*="style_head-table-practice__"], [class*="style_my-answer-list__"] :is([class*="style_my-answer-title__"], [class*="style_time__"]), :is([class*="style_content-area__"], [class*="style_base-info-bar__"]) [class*="style_title__"], [class*="Result_wrap__"] [class*="Result_report-tab__"]) { padding-left: 0 !important; padding-right: 0 !important; }
html.ielts-wb-pure [class*="style_search-label__"] { padding-left: 0 !important; width: auto !important; margin-right: 12px !important; color: var(--ink-2) !important; }
html.ielts-wb-pure :is([class*="style_container-table-listen__"], [class*="style_container-table-read__"], [class*="style_write-task-table__"], [class*="style_write-order-table__"], [class*="style_speak-part2-table"], [class*="style_speak-order-table__"]) { margin-top: 0 !important; box-shadow: none !important; border: none !important; border-radius: 0 !important; overflow: visible !important; }
html.ielts-wb-pure :is([class*="style_search-btn__"], [class*="style_category-btn-item__"]), html.ielts-wb-pure [class*="List_menus__"] a { display: inline-flex !important; align-items: center !important; justify-content: center !important; text-align: center !important; background-color: transparent !important; color: var(--ink-2) !important; border: none !important; border-radius: 8px !important; transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure [class*="List_menus__"] a { background: transparent !important; font-weight: 400 !important; }
html.ielts-wb-pure :is([class*="style_status-search__"], [class*="style_status-search-vip__"]) [class*="style_status-search-item__"][class*="style_active__"] [class*="style_status-search-radio__"]::after { background-color: var(--accent) !important; }
html.ielts-wb-pure [class*="style_search-table-head__"] { background-color: var(--canvas) !important; color: var(--ink-2) !important; border: none !important; border-bottom: 1px solid var(--hairline) !important; padding: 0 !important; }
html.ielts-wb-pure [class*="style_search-table-head__"] [class*="style_head-wrap__"] { margin: 0 !important; padding: 0 !important; box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_write-tag-task__"] { color: var(--ink-2) !important; background-color: transparent !important; border: none !important; border-radius: 8px !important; padding: 0 !important; }
html.ielts-wb-pure [class*="style_question-title__"] [class*="style_difficult-label__"], html.ielts-wb-pure [class*="style_question-title__"] [class*="style_difficult-label__"]:is([class*="style_difficult__"], [class*="style_easy__"]), html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_wall__"] :is([class*="style_success__"], [class*="style_fail__"]), html.ielts-wb-pure [class*="style_write__"] [class*="style_title-left__"] [class*="style_tag__"], html.ielts-wb-pure [class*="style_my-answer-title__"] [class*="style_draft__"] { background: var(--surface) !important; color: var(--ink-2) !important; border: none !important; border-radius: 8px !important; }
html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]) [class*="style_question-item-content__"] { width: calc(100% + 24px) !important; margin: 0 -12px !important; padding: 0 12px !important; box-sizing: border-box !important; border: none !important; box-shadow: none !important; border-radius: 8px !important; }
html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_question-item-content__"] { position: relative !important; top: 0 !important; width: calc(100% + 24px) !important; box-shadow: none !important; background-color: var(--fill-hover) !important; }
html.ielts-wb-pure [class*="style_write-task-table__"] :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_question-item-content__"] { height: 96px !important; line-height: 96px !important; }
html.ielts-wb-pure [class*="style_write-task-table__"] :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_question-item-content__"] [class*="style_question-title__"] [class*="style_question-name__"] { margin-top: 22px !important; color: var(--ink) !important; }
html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_question-title__"], html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_question-item-content__"] [class*="style_question-title__"] { margin-top: 0 !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_practice-list__"] :is([class*="style_table-title__"], [class*="style_question-title__"]) { flex: 1 1 0 !important; width: auto !important; min-width: 0 !important; margin-right: 0 !important; padding-right: 16px !important; }
html.ielts-wb-pure [class*="style_practice-list__"] :is([class*="style_question-title-text__"], [class*="style_question-name__"]), html.ielts-wb-pure [class*="style_write-answer__"] [class*="style_stem__"] img { max-width: 100% !important; }
html.ielts-wb-pure [class*="style_practice-list__"] :is([class*="style_table-topic__"], [class*="style_table-sence__"], [class*="style_table-last__"], [class*="style_table-lookCount__"], [class*="style_table-record__"]) { flex: 0 0 88px !important; width: 88px !important; margin-right: 16px !important; text-align: center !important; white-space: nowrap !important; }
html.ielts-wb-pure [class*="style_practice-list__"] [class*="style_table-practice__"] { flex: 0 0 180px !important; width: 180px !important; min-width: 180px !important; white-space: nowrap !important; overflow: visible !important; }
html.ielts-wb-pure :is([class*="style_write-task-table__"], [class*="style_write-order-table__"], [class*="style_speak-part2-table"], [class*="style_speak-order-table__"]) [class*="style_table-practice__"] { flex: 0 0 144px !important; width: 144px !important; min-width: 144px !important; white-space: nowrap !important; }
html.ielts-wb-pure [class*="style_head-table-practice__"] { text-align: right !important; white-space: nowrap !important; }
html.ielts-wb-pure [class*="style_table-practice-jump__"] { display: flex !important; align-items: center !important; justify-content: flex-end !important; flex-wrap: nowrap !important; gap: 4px !important; margin-right: -8px !important; padding: 0 !important; text-align: right !important; white-space: nowrap !important; top: 0 !important; }
html.ielts-wb-pure [class*="style_table-record-jump__"] { top: 0 !important; white-space: nowrap !important; }
html.ielts-wb-pure [class*="style_table-jump__"] { display: inline-flex !important; align-items: center !important; justify-content: center !important; flex-shrink: 0 !important; box-sizing: border-box !important; width: auto !important; min-width: 0 !important; height: 32px !important; line-height: 32px !important; padding: 0 8px !important; margin: 0 !important; border-radius: 8px !important; text-align: center !important; text-decoration: none !important; white-space: nowrap !important; background: transparent !important; transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_table-jump-text__"] { display: inline-block !important; flex-shrink: 0 !important; width: auto !important; line-height: 1 !important; text-align: center !important; text-decoration: none !important; white-space: nowrap !important; color: var(--ink) !important; transition: color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_table-jump-text__"]:hover { text-decoration: none !important; }
html.ielts-wb-pure :is(:is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_table-jump__"], [class*="Result_wrap__"] [class*="Result_report-table__"] th, [class*="Result_wrap__"] [class*="Result_writing-list__"] li) { background: var(--surface) !important; }
html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_table-jump__"]:hover [class*="style_table-jump-text__"], html.ielts-wb-pure [class*="style_question-item-vip__"]:hover [class*="style_question-item-content__"] [class*="style_table-jump__"]:hover [class*="style_table-jump-text__"], html.ielts-wb-pure [class*="style_table-jump__"]:hover [class*="style_table-jump-text__"] { color: #FFFFFF !important; text-decoration: none !important; }
html.ielts-wb-pure [class*="List_content__"], html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_audio-disabled__"] { width: 100% !important; }
html.ielts-wb-pure :is([class*="List_main__"], [class*="List_box__"], [class*="Question_question__"]) { width: 100% !important; box-sizing: border-box !important; background: transparent !important; box-shadow: none !important; border: none !important; border-radius: 0 !important; }
html.ielts-wb-pure [class*="List_main__"] { margin: 0 0 36px 0 !important; padding: 0 !important; }
html.ielts-wb-pure [class*="List_menus__"] { margin-left: 0 !important; }
html.ielts-wb-pure [class*="List_box__"], html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report__"] { padding: 24px 0 !important; }
html.ielts-wb-pure [class*="List_test-title__"] { padding-left: 0 !important; }
html.ielts-wb-pure [class*="List_question-list__"] { display: flex !important; justify-content: flex-start !important; gap: 24px !important; }
html.ielts-wb-pure [class*="List_test-box__"] { flex: 1 !important; width: auto !important; display: flex !important; gap: 16px !important; }
html.ielts-wb-pure [class*="List_test-box__"] [class*="List_item__"] { flex: 1 !important; width: auto !important; border: none !important; box-shadow: none !important; border-radius: 8px !important; background: transparent !important; transition: background-color 0.14s ease !important; }
html.ielts-wb-pure [class*="List_test-box__"] [class*="List_item-box__"] { border: none !important; background: transparent !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="List_test-mask__"] { background: rgba(255, 255, 255, 0.92) !important; border-radius: 8px !important; }
html.ielts-wb-pure [class*="List_test-mask__"] p { display: flex !important; align-items: center !important; justify-content: center !important; text-align: center !important; transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure :is([class*="List_start-btn__"], [class*="List_report-btn__"]), html.ielts-wb-pure [class*="style_liuxue-button__"][class*="style_button-primary__"], html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_answer-btn__"] span:first-child, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_writing-btn__"] span[class*="Result_btn-left__"] { background: var(--accent) !important; color: #FFFFFF !important; border: none !important; border-radius: 8px !important; }
html.ielts-wb-pure :is([class*="List_start-btn__"], [class*="List_report-btn__"]):hover, html.ielts-wb-pure [class*="style_liuxue-button__"][class*="style_button-primary__"]:hover { background: var(--accent-hover) !important; border: none !important; color: #FFFFFF !important; }
html.ielts-wb-pure [class*="List_again-btn__"]:hover, html.ielts-wb-pure [class*="style_liuxue-button__"]:hover, html.ielts-wb-pure [class*="style_liuxue-button__"]:is([class*="style_button-default__"], [class*="style_button-info__"], [class*="style_button-tag__"]):hover, html.ielts-wb-pure [class*="style_title-num-analysis__"] [class*="style_title-num-list__"] [class*="style_normal__"]:hover, html.ielts-wb-pure [class*="style_write-sheet__"][class*="style_title-num-list__"] [class*="style_normal__"]:hover { background: var(--fill-pressed) !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="Question_score__"] { flex: 1 !important; width: auto !important; margin-right: 0 !important; }
html.ielts-wb-pure [class*="style_question-header-bar__"] { padding: 16px 0 !important; }
html.ielts-wb-pure [class*="style_liuxue-button__"], html.ielts-wb-pure [class*="List_again-btn__"], html.ielts-wb-pure [class*="style_write__"] [class*="style_title-right__"] [class*="style_writing-btn__"] span, html.ielts-wb-pure [class*="style_content-area__"] [class*="style_title__"] [class*="style_text3__"], html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_answer-btn__"] span:last-child, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_writing-btn__"] span[class*="Result_btn-right__"], html.ielts-wb-pure [class*="WritingButton_writing-btn__"]:not([class*="WritingButton_writing-analysis__"]) > span:last-child { background: var(--surface) !important; border: none !important; border-radius: 8px !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_liuxue-button__"] { transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_liuxue-button__"]:hover, html.ielts-wb-pure [class*="style_liuxue-button__"]:is([class*="style_button-default__"], [class*="style_button-info__"], [class*="style_button-tag__"]):hover { border: none !important; }
html.ielts-wb-pure [class*="style_contral__"] { background: var(--accent) !important; transition: background-color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_contral__"]:hover, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_answer-btn__"] span:first-child:hover, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_writing-btn__"] span[class*="Result_btn-left__"]:hover { background: var(--accent-hover) !important; }
html.ielts-wb-pure [class*="style_disabled__"] :is([class*="style_contral__"], [class*="style_contral__"]:hover, [class*="style_progress__"] [class*="style_pass__"], [class*="style_progress__"] [class*="style_pass__"] a) { background: var(--chart-muted) !important; }
html.ielts-wb-pure [class*="style_progress__"] [class*="style_pass__"] a { background: var(--accent) !important; border-color: var(--canvas) !important; box-shadow: none !important; }
html.ielts-wb-pure [class*="style_answer-frame__"] [class*="style_answer-warp__"] { gap: 24px !important; border-bottom: 1px solid var(--hairline) !important; background: var(--canvas) !important; border-radius: 0 !important; }
html.ielts-wb-pure [class*="style_answer-frame__"] [class*="style_answer-frame-nav__"] a { margin: 0 !important; color: var(--ink-2) !important; }
html.ielts-wb-pure [class*="style_answer-frame__"] [class*="style_answer-frame-nav__"][class*="style_active__"] a::after { width: 100% !important; margin-left: 0 !important; }
html.ielts-wb-pure [class*="style_nologin__"] { color: var(--ink-2) !important; }
html.ielts-wb-pure [class*="style_write__"], html.ielts-wb-pure [class*="style_content-area__"], html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-list__"], html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-con__"], html.ielts-wb-pure [class*="style_paper-wrap__"] > [class*="style_header__"], html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_lyric__"], html.ielts-wb-pure [class*="style_audio-warp-w__"], html.ielts-wb-pure [class*="Result_wrap__"] { width: var(--page-w-wide) !important; max-width: 1160px !important; min-width: 0 !important; }
html.ielts-wb-pure [class*="style_write__"] { margin: 0 auto !important; padding-bottom: 48px !important; }
html.ielts-wb-pure [class*="style_write-wrap__"], html.ielts-wb-pure [class*="style_write-main__"] { height: auto !important; min-height: 0 !important; }
html.ielts-wb-pure [class*="style_write-main__"] > div, html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report__"] { box-shadow: none !important; border-radius: 0 !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-title__"] { width: 100% !important; border-radius: 0 !important; overflow: visible !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_title__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_title__"] { box-sizing: border-box !important; width: 100% !important; padding: 16px 0 !important; border-bottom: 1px solid var(--hairline) !important; border-radius: 0 !important; background: var(--canvas) !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_stem__"] { width: 100% !important; padding: 24px 0 !important; box-sizing: border-box !important; border-radius: 0 !important; }
html.ielts-wb-pure :is([class*="style_write__"], [class*="style_result-stem__"]) [class*="style_stem-question__"] { margin: 0 !important; line-height: 1.75 !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_stem-question__"], html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_audio-warp-w__"] { padding: 0 !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] { display: flex !important; width: 100% !important; padding-bottom: 0 !important; border-radius: 0 !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > div, html.ielts-wb-pure [class*="style_lyric-wrap__"] :is([class*="style_lyric-con-l__"], [class*="style_lyric-con-r__"]) { min-width: 0 !important; box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > .result-left { flex: 1 1 50% !important; width: 50% !important; padding-right: 24px !important; border-right: 1px solid var(--hairline) !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > [class*="style_result-stem__"] { flex: 1 1 50% !important; width: 50% !important; padding: 24px 0 36px 24px !important; }
html.ielts-wb-pure [class*="style_write__"] [class*="style_result-content__"] > .result-left[data-ielts-wb-empty-left="1"] + [class*="style_result-stem__"] { flex: 1 1 100% !important; width: 100% !important; max-width: none !important; margin: 0 !important; padding: 24px 0 36px 0 !important; }
html.ielts-wb-pure [class*="style_result-stem__"] [class*="style_stem-content__"] { height: auto !important; max-height: none !important; overflow: visible !important; padding-right: 0 !important; }
html.ielts-wb-pure [class*="style_result-stem__"] [class*="style_stem-question__"] { padding-top: 0 !important; }
html.ielts-wb-pure [class*="style_result-stem__"] [class*="style_stem-question__"] img { max-width: 100% !important; height: auto !important; margin-top: 16px !important; border-radius: 12px !important; }
html.ielts-wb-pure [class*="style_record__"] [class*="style_result-warp__"] > div { height: auto !important; min-height: 360px !important; max-height: none !important; overflow: visible !important; padding-bottom: 24px !important; }
html.ielts-wb-pure [class*="style_my-answer-warp__"] { padding-right: 0 !important; background: var(--canvas) !important; }
html.ielts-wb-pure [class*="style_my-answer-warp__"] [class*="style_my-answer__"], html.ielts-wb-pure [class*="style_my-answer-warp__"][class*="style_isResult__"] [class*="style_my-answer__"] { padding: 16px 0 0 0 !important; }
html.ielts-wb-pure [class*="style_my-answer-list__"] [class*="style_answer__"] div[class*="style_more__"] { width: 100% !important; border-top: 1px solid var(--hairline) !important; color: var(--ink-2) !important; text-decoration: none !important; }
html.ielts-wb-pure [class*="style_my-answer-list__"] [class*="style_answer__"] div[class*="style_more__"] i { background-image: none !important; background-color: currentColor !important; -webkit-mask: var(--wb-chevron-down) !important; mask: var(--wb-chevron-down) !important; }
html.ielts-wb-pure [class*="style_paper-wrap__"] [class*="style_nav__"], html.ielts-wb-pure :is([class*="style_write__"], [class*="style_content-area__"]) > [class*="style_nav__"] { padding: 0 !important; justify-content: center !important; gap: 32px !important; }
html.ielts-wb-pure [class*="style_nav-item__"]:hover [class*="style_time-line__"] [class*="style_time__"] { border-color: var(--accent) !important; color: var(--accent) !important; background: var(--surface) !important; }
html.ielts-wb-pure [class*="style_nav-item__"][class*="style_active__"] [class*="style_time-line__"] [class*="style_time__"], html.ielts-wb-pure [class*="style_title-num-analysis__"] [class*="style_title-num-list__"] :is([class*="style_actived__"], [class*="style_actived__"]:hover), html.ielts-wb-pure [class*="style_write-sheet__"][class*="style_title-num-list__"] :is([class*="style_actived__"], [class*="style_actived__"]:hover) { background: var(--accent) !important; border-color: var(--accent) !important; color: #FFFFFF !important; box-shadow: none !important; }
html.ielts-wb-pure [class*="style_speak__"] { width: var(--page-w-narrow) !important; max-width: 960px !important; min-width: 0 !important; margin: 0 auto !important; padding-bottom: 96px !important; }
html.ielts-wb-pure [class*="style_speak__"] > div:first-child, html.ielts-wb-pure [class*="style_content-area__"] :is([class*="style_content__"], [class*="style_content-wrap__"]), html.ielts-wb-pure [class*="style_base-info-bar__"], html.ielts-wb-pure [class*="Result_wrap__"] :is([class*="Result_report__"], [class*="Result_report-box__"]) { width: 100% !important; max-width: 100% !important; }
html.ielts-wb-pure [class*="style_speak-main__"] { width: 100% !important; min-width: 0 !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_title__"] span { color: var(--ink) !important; font-weight: 600 !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem__"] { width: 100% !important; padding: 24px 0 !important; box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-content__"] { width: 100% !important; box-sizing: border-box !important; background: var(--surface) !important; border-radius: 12px !important; overflow: hidden !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] { height: 64px !important; border-radius: 12px 12px 0 0 !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_audio__"] { box-sizing: border-box !important; width: 100% !important; height: 64px !important; padding: 0 24px !important; background: var(--surface) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_contral__"] { margin-left: 0 !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_operate__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_Operate__"] { display: inline-flex !important; align-items: center !important; gap: 4px !important; padding-right: 0 !important; color: var(--ink-2) !important; background-image: none !important; text-decoration: none !important; transition: color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_operate__"]::after, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_Operate__"]::after { content: "" !important; display: inline-block !important; width: 14px !important; height: 14px !important; flex-shrink: 0 !important; background-color: currentColor !important; -webkit-mask: var(--wb-chevron-up) !important; mask: var(--wb-chevron-up) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_operate__"][class*="style_isDown__"]::after, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_Operate__"]::after { transform: rotate(180deg) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-warp__"] { padding: 24px !important; border-top: 1px solid var(--hairline) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-question__"] { padding-right: 0 !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_no-login__"] { margin: 24px 0 !important; border-radius: 12px !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_item__"] { margin: 0 !important; padding-top: 24px !important; padding-bottom: 24px !important; min-height: 0 !important; border-bottom: 1px solid var(--hairline) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_item__"]:last-child { border-bottom: none !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_item__"] [class*="style_avator__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_item__"] [class*="style_avator__"] [class*="style_img-wrap__"] { border-color: var(--hairline) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_user__"] [class*="style_tag__"] { background: var(--surface) !important; border: none !important; border-radius: 8px !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"] [class*="style_progress__"] a, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"] [class*="style_progress__"] a::after { background: var(--ink-2) !important; border-color: var(--canvas) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_star__"] { background: var(--surface) !important; color: var(--ink-2) !important; border-radius: 8px !important; font-variant-numeric: tabular-nums !important; transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_star__"]::before { filter: grayscale(1) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_star__"][class*="style_active__"] { background: var(--fill-selected) !important; color: var(--ink) !important; font-weight: 500 !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_text-warp__"] { width: auto !important; max-width: calc(100% - 71px) !important; margin: 16px 0 0 71px !important; color: var(--ink) !important; box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"], html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] { position: fixed !important; top: auto !important; left: 0 !important; right: 0 !important; bottom: 0 !important; width: 100% !important; height: 64px !important; box-sizing: border-box !important; z-index: 98 !important; display: block !important; visibility: visible !important; pointer-events: auto !important; background: var(--canvas) !important; box-shadow: none !important; border-top: 1px solid var(--floating-hairline) !important; }
html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"] > [class*="style_footer-warp__"], html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] > [class*="style_footer-warp__"] { display: flex !important; align-items: center !important; width: 100% !important; height: 100% !important; padding: 0 !important; box-sizing: border-box !important; visibility: visible !important; pointer-events: auto !important; background: var(--canvas) !important; box-shadow: none !important; }
html.ielts-wb-pure [class*="style_footer__"] [class*="style_footer-warp__"] ul { width: var(--page-w-narrow) !important; max-width: 960px !important; min-width: 0 !important; height: 36px !important; margin: 0 auto !important; padding: 0 !important; display: flex !important; align-items: center !important; gap: 8px !important; overflow-x: auto !important; }
html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"] [class*="style_footer-warp__"] ul li, html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] [class*="style_footer-warp__"] ul li { flex: 0 0 auto !important; display: inline-flex !important; align-items: center !important; justify-content: center !important; width: 36px !important; height: 36px !important; margin-right: 0 !important; padding: 0 !important; line-height: 1 !important; font-size: 14px !important; font-weight: 500 !important; font-variant-numeric: tabular-nums !important; border-radius: 8px !important; border: 1px solid transparent !important; background: var(--surface) !important; color: var(--ink) !important; box-shadow: none !important; cursor: pointer !important; transition: background-color 0.14s ease, color 0.14s ease !important; }
html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"] [class*="style_footer-warp__"] ul li:hover, html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] [class*="style_footer-warp__"] ul li:hover { background: var(--fill-pressed) !important; border-color: transparent !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"] [class*="style_footer-warp__"] ul li[class*="style_active__"], html.ielts-wb-pure [class*="style_speak__"] ~ [class*="style_footer__"] [class*="style_footer-warp__"] ul li[class*="style_active__"]:hover, html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] [class*="style_footer-warp__"] ul li[class*="style_active__"], html.ielts-wb-pure [class*="style_speak__"] [class*="style_footer__"] [class*="style_footer-warp__"] ul li[class*="style_active__"]:hover { background: var(--accent) !important; border-color: var(--accent) !important; color: #FFFFFF !important; font-weight: 600 !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_content-wrap__"] { background: var(--canvas) !important; box-shadow: none !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_content__"] { width: min(800px, calc(100% - 48px)) !important; max-width: 800px !important; min-width: 0 !important; box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_question-header__"] [class*="style_audio__"], html.ielts-wb-pure [class*="style_full-lyric-wrap__"] [class*="style_item__"] [class*="style_text__"] { flex: 1 1 0 !important; width: auto !important; min-width: 0 !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_question-header__"] [class*="style_switch-stem__"] { display: inline-flex !important; align-items: center !important; justify-content: center !important; gap: 4px !important; padding: 0 12px !important; background: var(--surface) !important; border: none !important; border-radius: 8px !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_question-header__"] [class*="style_switch-stem__"] b { top: 0 !important; width: 14px !important; height: 14px !important; margin: 0 !important; flex-shrink: 0 !important; background-image: none !important; background-color: currentColor !important; transform: rotate(180deg) !important; -webkit-mask: var(--wb-chevron-up) !important; mask: var(--wb-chevron-up) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_question-header__"] [class*="style_switch-stem__"][class*="style_open__"] > b, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_Operate__"][class*="style_isDown__"]::after { transform: rotate(0deg) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_ready__"] [class*="style_record-btn__"] { display: flex !important; align-items: center !important; justify-content: center !important; background-image: none !important; background-color: var(--accent) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_ready__"] [class*="style_record-btn__"]:hover { background-color: var(--accent-hover) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_ready__"] [class*="style_record-btn__"]::after { content: "" !important; display: block !important; width: 24px !important; height: 24px !important; background-color: #FFFFFF !important; -webkit-mask: var(--wb-mic-icon) !important; mask: var(--wb-mic-icon) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_footer__"] { background-color: var(--surface) !important; border-top: 1px solid var(--hairline) !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_footer__"] [class*="style_number-card__"], html.ielts-wb-pure [class*="style_footer-page__"] > div, html.ielts-wb-pure [class*="style_write-answer__"] [class*="style_content__"] { background: var(--canvas) !important; border-radius: 12px !important; box-shadow: none !important; }
html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_footer__"] [class*="style_number-card__"], html.ielts-wb-pure [class*="style_footer-page__"] > div { border-color: var(--hairline) !important; }
html.ielts-wb-pure :is([class*="style_content-area__"], [class*="style_title-num__"] > [class*="style_title-num-list__"], [class*="style_title-num__"] > [class*="style_title-num-con__"], [class*="style_paper-wrap__"] > [class*="style_header__"]) { margin-left: auto !important; margin-right: auto !important; }
html.ielts-wb-pure [class*="style_title-num-place__"] { background: transparent !important; box-shadow: none !important; border: none !important; }
html.ielts-wb-pure [class*="style_title-num-place__"] > [class*="style_title-num__"] { position: fixed !important; left: 0 !important; right: 0 !important; bottom: 0 !important; width: 100% !important; background: var(--canvas) !important; box-shadow: none !important; border-top: 1px solid var(--floating-hairline) !important; }
html.ielts-wb-pure [class*="style_title-num-analysis__"] [class*="style_title-num-list__"] > div, html.ielts-wb-pure [class*="style_title-num-analysis__"] [class*="style_title-num-list__"] :is([class*="style_normal__"], [class*="style_error__"]), html.ielts-wb-pure [class*="style_write-sheet__"][class*="style_title-num-list__"] [class*="style_normal__"] { background: var(--surface) !important; color: var(--ink) !important; border: 1px solid transparent !important; border-radius: 8px !important; box-shadow: none !important; font-variant-numeric: tabular-nums !important; }
html.ielts-wb-pure [class*="style_title-num__"] [class*="style_part-expand__"] [class*="style_actived__"] { border-color: var(--accent) !important; border-radius: 8px !important; }
html.ielts-wb-pure [class*="style_content-area__"] :is([class*="style_content__"], [class*="style_content-wrap__"]), html.ielts-wb-pure [class*="style_base-info-bar__"] { min-width: 0 !important; box-sizing: border-box !important; }
html.ielts-wb-pure :is([class*="style_content-area__"], [class*="style_base-info-bar__"]) [class*="style_title__"] { border-bottom: 1px solid var(--hairline) !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_title__"] [class*="style_text1__"] { left: 0 !important; width: auto !important; max-width: calc(100% - 360px) !important; overflow: hidden !important; text-overflow: ellipsis !important; white-space: nowrap !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_title__"] [class*="style_text3__"] { margin-right: 0 !important; margin-left: 16px !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_audio__"], html.ielts-wb-pure [class*="style_content-area__"] [class*="style_audio__"][class*="style_audioResult__"] { margin: 16px 0 0 0 !important; overflow: visible !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_audio__"] [class*="style_lyric-switch__"] { color: var(--ink-2) !important; text-decoration: none !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_audio__"] [class*="style_lyric-switch__"]::after { filter: brightness(0) saturate(100%) opacity(0.55) !important; }
html.ielts-wb-pure [class*="style_content-area__"] [class*="style_lyric-wrap__"], html.ielts-wb-pure [class*="style_content-area__"] [class*="style_lyric-wrap__"][class*="style_lyricResult__"] { margin: 0 !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] [class*="style_lyric-con-l__"] { border-right-color: var(--hairline) !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] :is([class*="style_lyric__"], [class*="style_lyric-con-l2__"], [class*="style_translation-wrap__"]) { padding-left: 0 !important; padding-right: 24px !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] [class*="style_analys-wrap__"] { padding: 16px 0 0 24px !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] :is([class*="style_lyric-con-l-line__"], [class*="style_mask-top1__"]) { left: 0 !important; max-width: calc(50% - 24px) !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] [class*="style_lyric-con-r-line__"] { left: 24px !important; max-width: calc(100% - 24px) !important; }
html.ielts-wb-pure [class*="style_lyric-wrap__"] [class*="style_mask-top2__"] { right: 0 !important; max-width: calc(50% - 24px) !important; }
html.ielts-wb-pure [class*="style_gap-filing-title__"] input:focus { box-shadow: 0 0 0 2px var(--accent) !important; border-color: var(--accent) !important; }
html.ielts-wb-pure :is([class*="style_answer-con__"], [class*="style_answer-con__"] [class*="style_analysis-con__"]) { width: auto !important; max-width: 100% !important; box-sizing: border-box !important; }
html.ielts-wb-pure :is([class*="style_write-answer__"], [class*="Test_wrap__"]) { min-width: 0 !important; }
html.ielts-wb-pure [class*="style_write-answer__"] [class*="style_content-wrap__"], html.ielts-wb-pure #__next > [class*="style_answer-warp__"], html.ielts-wb-pure #__next > div > [class*="style_answer-warp__"] { background-color: var(--surface) !important; }
html.ielts-wb-pure [class*="style_write-answer__"] [class*="style_user-answer__"] { padding-left: 24px !important; }
html.ielts-wb-pure [class*="style_write-answer__"] [class*="style_user-answer-card__"] { border-color: var(--hairline) !important; border-radius: 12px !important; }
html.ielts-wb-pure #__next > [class*="style_warp__"] { min-width: 0 !important; background: var(--canvas) !important; }
html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_lyric__"], html.ielts-wb-pure [class*="style_audio-warp-w__"], html.ielts-wb-pure [class*="Result_wrap__"] :is([class*="Result_report__"], [class*="Result_report-box__"]) { box-sizing: border-box !important; }
html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_right-wrap__"], html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_writing-list__"] li { flex: 1 1 0 !important; width: auto !important; min-width: 0 !important; border-radius: 12px !important; }
html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_right-wrap__"] { box-shadow: none !important; }
html.ielts-wb-pure [class*="style_top-bar__"] { border-bottom-color: var(--hairline) !important; }
html.ielts-wb-pure [class*="style_top-bar__"] [class*="style_tabs__"] { border: none !important; border-radius: 8px !important; background: transparent !important; gap: 4px !important; }
html.ielts-wb-pure [class*="style_top-bar__"] [class*="style_tabs__"] li { color: var(--ink-2) !important; border-radius: 8px !important; }
html.ielts-wb-pure [class*="style_full-lyric-wrap__"] [class*="style_item__"]:is([class*="style_active__"], [class*="style_pause__"]) [class*="style_defaultText__"] { background: var(--accent-tint-opaque) !important; color: var(--ink-2) !important; }
html.ielts-wb-pure [class*="style_full-lyric-wrap__"] [class*="style_item__"]:hover [class*="style_defaultText__"] p { background: var(--accent-tint) !important; }
html.ielts-wb-pure [class*="style_simple-lyric-wrap__"] [class*="style_lyric-warp__"] { width: 100% !important; max-width: 830px !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_banner-box__"] { width: min(708px, 100%) !important; border-radius: 12px !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report-tab__"] { border-bottom-color: var(--hairline) !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report-tab__"] span[class*="Result_active__"]::after { bottom: 0 !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report-table__"] { border-color: var(--hairline) !important; border-radius: 8px !important; overflow: hidden !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_report-table__"] :is(th, td) { border-color: var(--hairline) !important; color: var(--ink) !important; }
html.ielts-wb-pure [class*="Result_wrap__"] [class*="Result_writing-list__"] { gap: 24px !important; }
html.ielts-wb-pure :is([class*="style_practice-list__"] [class*="style_nav__"] [class*="style_nav-item__"], [class*="style_ui-label-search__"] [class*="style_label__"], [class*="style_ui-label-search__"] [class*="style_expand-operation__"], [class*="style_ui-label-search__"] [class*="style_expand-operation__"][class*="style_vip__"], [class*="style_status-search-text__"], [class*="style_question-header-bar__"] [class*="style_back-view__"], [class*="style_question-header-bar__"] [class*="style_operate-item__"], [class*="style_speak-main__"] [class*="style_user__"] [class*="style_tag__"] i, [class*="style_answer-con__"] [class*="style_analysis-title__"]) { color: var(--ink-2) !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"]:not([class*="style_active__"]):hover [class*="style_ui-question-type-nav-item-text__"], html.ielts-wb-pure [class*="style_write__"] [class*="style_title-left__"] span, html.ielts-wb-pure :is(.ant-pagination-item:hover a, [class*="style_practice-list__"] [class*="style_nav__"] [class*="style_nav-item__"][class*="style_nav-item-active__"], [class*="style_practice-list__"] [class*="style_nav__"] [class*="style_nav-item__"]:hover, [class*="style_ui-label-search__"] [class*="style_expand-operation__"]:hover, [class*="style_ui-label-search__"] [class*="style_expand-operation__"][class*="style_vip__"]:hover, [class*="style_search-table-head__"] [class*="style_head-name__"], [class*="style_question-header-bar__"] [class*="style_back-view__"]:hover, [class*="style_question-header-bar__"] [class*="style_operate-item__"]:hover, [class*="style_answer-frame__"] [class*="style_answer-frame-nav__"][class*="style_active__"] a, [class*="style_answer-frame__"] [class*="style_answer-frame-nav__"]:hover a, [class*="style_my-answer-list__"] [class*="style_answer__"] [class*="style_text-box__"], [class*="style_nav-item__"]:hover [class*="style_type__"], [class*="style_nav-item__"][class*="style_active__"] [class*="style_type__"], [class*="style_speak-main__"] [class*="style_user__"] [class*="style_name__"], [class*="style_answer-con__"] [class*="style_analysis-title__"]:hover, [class*="Result_wrap__"] [class*="Result_report-tab__"] span:hover, [class*="Result_wrap__"] [class*="Result_report-tab__"] span[class*="Result_active__"]), html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover :is([class*="style_question-name__"], [class*="style_table-record-text__"], [class*="style_table-jump-text__"]), html.ielts-wb-pure [class*="style_question-item-vip__"]:hover [class*="style_question-item-content__"] :is([class*="style_question-name__"], [class*="style_table-record-text__"], [class*="style_table-jump-text__"]) { color: var(--ink) !important; }
html.ielts-wb-pure :is([class*="style_nologin__"] a, [class*="style_speak-answer__"] [class*="style_update-text__"][class*="style_unupdate__"], [class*="style_speak-answer__"] [class*="style_update-text__"][class*="style_error__"] > span span, [class*="style_title-num__"] [class*="style_part-expand__"] [class*="style_normal__"]:hover, [class*="style_section__"]:hover, [class*="style_single-checked2__"], [class*="style_multiple-checked2__"], [class*="style_gap-filing-title__"] input, [class*="style_drag-filing__"] input, [class*="style_speedList__"] li:hover, [class*="style_speedList__"] li[class*="style_active__"], [class*="Result_wrap__"] [class*="Result_writing-box__"] p:first-child span, [class*="Result_wrap__"] [class*="Result_writing-box__"] p:nth-child(2) span), html.ielts-wb-pure [class*="style_section__"]:is([class*="style_active__"], :hover) :is([class*="style_cn1__"], [class*="style_cn2__"]), html.ielts-wb-pure [class*="style_left-wrap__"] ul li:is(:hover, [class*="style_active__"], [class*="style_pause__"]) i, html.ielts-wb-pure [class*="style_full-lyric-wrap__"] [class*="style_item__"]:hover :is([class*="style_english__"], [class*="style_chinese__"], [class*="style_defaultText__"]), html.ielts-wb-pure [class*="style_full-lyric-wrap__"] [class*="style_item__"][class*="style_active__"] :is([class*="style_english__"], [class*="style_chinese__"]), html.ielts-wb-pure [class*="style_simple-lyric-wrap__"] :is([class*="style_english__"], [class*="style_chinese__"], [class*="style_defaultText__"]) { color: var(--accent) !important; }
html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"][class*="style_isPause__"] [class*="style_progress__"] a, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"][class*="style_isPause__"] [class*="style_progress__"] a::after, html.ielts-wb-pure :is([class*="style_question-item__"], [class*="style_question-item-vip__"]):hover [class*="style_table-jump__"]:hover, html.ielts-wb-pure :is([class*="style_progress__"], [class*="style_volume-content-progress__"]) [class*="style_pass__"], html.ielts-wb-pure [class*="style_footer-page__"] > div ul li:hover, html.ielts-wb-pure :is([class*="style_table-jump__"]:hover, [class*="style_switch__"][class*="style_checked__"]), html.ielts-wb-pure [class*="style_single-checked__"] > div, html.ielts-wb-pure :is([class*="style_multiple-checked__"], [class*="style_checkbox-checked__"]) { background: var(--accent) !important; }
html.ielts-wb-pure :is([class*="style_write__"] [class*="style_title-right__"] [class*="style_writing-btn__"] span:hover, [class*="style_speak-answer__"] [class*="style_question-header__"] [class*="style_switch-stem__"]:hover, [class*="style_content-area__"] [class*="style_title__"] [class*="style_text3__"]:hover, [class*="Result_wrap__"] [class*="Result_answer-btn__"] span:last-child:hover, [class*="Result_wrap__"] [class*="Result_writing-btn__"] span[class*="Result_btn-right__"]:hover, [class*="WritingButton_writing-btn__"]:not([class*="WritingButton_writing-analysis__"]) > span:last-child:hover) { background: var(--fill-pressed) !important; }
html.ielts-wb-pure :is([class*="style_search-btn__"], [class*="style_category-btn-item__"]):not([class*="style_active__"]):hover, html.ielts-wb-pure :is([class*="style_search-btn__"], [class*="style_category-btn-item__"])[class*="style_vip__"]:not([class*="style_active__"]):hover, html.ielts-wb-pure [class*="List_menus__"] a:hover, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_star__"]:hover, html.ielts-wb-pure [class*="style_top-bar__"] [class*="style_tabs__"] li:hover { background: var(--fill-hover) !important; color: var(--ink) !important; }
html.ielts-wb-pure :is([class*="style_search-btn__"], [class*="style_category-btn-item__"])[class*="style_active__"], html.ielts-wb-pure :is([class*="style_search-btn__"], [class*="style_category-btn-item__"])[class*="style_vip__"][class*="style_active__"], html.ielts-wb-pure [class*="List_menus__"] a:is([class*="List_active__"], [class*="List_active__"]:hover), html.ielts-wb-pure [class*="style_top-bar__"] [class*="style_tabs__"] li:is([class*="style_active__"], [class*="style_active__"]:hover) { background: var(--surface) !important; color: var(--ink) !important; font-weight: 500 !important; }
html.ielts-wb-pure :is([class*="style_nologin__"], [class*="style_my-answer-list__"] [class*="style_answer__"], [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"], [class*="style_speak-main__"] [class*="style_text-warp__"], [class*="style_content-area__"] [class*="style_audio__"], [class*="style_content-area__"] [class*="style_audio__"][class*="style_audioResult__"], [class*="style_simple-lyric-wrap__"] [class*="style_lyric-warp__"], [class*="style_answer-con__"], [class*="Result_wrap__"] [class*="Result_answer-box__"]) { background: var(--surface) !important; border-radius: 12px !important; }
html.ielts-wb-pure #__next > [class*="style_answer-warp__"] [class*="style_audio__"] [class*="style_progress__"], html.ielts-wb-pure #__next > div > [class*="style_answer-warp__"] [class*="style_audio__"] [class*="style_progress__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"] [class*="style_progress__"], html.ielts-wb-pure [class*="style_content-area__"] [class*="style_audio__"] [class*="style_progress__"], html.ielts-wb-pure :is([class*="style_stem-audio__"] [class*="style_progress__"], [class*="style_speak-answer__"] [class*="style_progress__"], [class*="style_time-line__"] [class*="style_line__"]) { background: var(--hairline) !important; }
html.ielts-wb-pure [class*="style_main-wrap__"] [class*="style_audio-warp__"] [class*="style_progress__"] { background: transparent !important; }
html.ielts-wb-pure :is([class*="style_status-search__"], [class*="style_status-search-vip__"]) [class*="style_status-search-item__"]:is([class*="style_active__"], :hover) [class*="style_status-search-radio__"], html.ielts-wb-pure [class*="style_speak-answer__"] [class*="style_footer__"] [class*="style_arror-group__"] > div:hover, html.ielts-wb-pure [class*="style_single-checked__"] { border-color: var(--accent) !important; }
html.ielts-wb-pure [class*="style_my-answer-list__"] [class*="style_time__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_stem-audio__"] :is([class*="style_duration__"], [class*="style_time__"]), html.ielts-wb-pure [class*="style_speak-main__"] :is([class*="style_record-list__"] [class*="style_time__"], [class*="style_loading__"], [class*="style_loading-nomore__"], [class*="style_record-list__"] [class*="style_countdown__"]) { color: var(--ink-2) !important; font-variant-numeric: tabular-nums !important; }
html.ielts-wb-pure :is([class*="style_my-answer-list__"] [class*="style_my-answer-title__"] > div i, [class*="style_content-area__"] [class*="style_title__"] [class*="style_text2__"] > span, [class*="style_base-info-bar__"] [class*="style_base-info__"] div i, [class*="Result_wrap__"] [class*="Result_banner-box__"] li p:last-child) { color: var(--accent) !important; font-variant-numeric: tabular-nums !important; }
html.ielts-wb-pure :is([class*="style_my-answer-list__"] [class*="style_answer__"] div[class*="style_more__"]:hover, [class*="style_speak-main__"] [class*="style_stem-audio__"] [class*="style_operate__"]:hover, [class*="style_speak-main__"] [class*="style_Operate__"]:hover, [class*="style_content-area__"] [class*="style_audio__"] [class*="style_lyric-switch__"]:hover) { color: var(--ink) !important; text-decoration: none !important; }
html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"] [class*="style_ui-question-type-nav-item-icon__"], html.ielts-wb-pure [class*="style_expand-operation__"] [class*="style_icon__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_user__"] [class*="style_tag__"]::after { filter: grayscale(1) !important; opacity: 0.65 !important; }
html.ielts-wb-pure [class*="style_question-header-bar__"] [class*="style_back-view__"]:hover [class*="style_back-icon__"], html.ielts-wb-pure [class*="style_question-header-bar__"] [class*="style_operate-item__"]:hover [class*="style_icon__"], html.ielts-wb-pure [class*="style_ui-question-type-nav__"] [class*="style_ui-question-type-nav-item__"][class*="style_active__"] [class*="style_ui-question-type-nav-item-icon__"], html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_star__"]:is(:hover, [class*="style_active__"])::before, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"] [class*="style_play__"]:hover::after, html.ielts-wb-pure [class*="style_speak-main__"] [class*="style_record-list__"] [class*="style_audio__"] [class*="style_pause__"]::after { filter: brightness(0) saturate(100%) opacity(0.88) !important; }
html.ielts-wb-pure #highlightNote-wrap, html.ielts-wb-pure :is([class*="lyric"], [class*="stem"], [class*="answer-con"], [class*="question"], [class*="passage"], [class*="article"], [class*="style_highlightNote-wrap__"], [class*="style_read-page__"]) { -webkit-user-select: text !important; user-select: text !important; }
html.ielts-wb-pure :is(.dxlogin-root, [class*="dxlogin"], .geetest_wind, .geetest_panel, .geetest_panel_box, [class*="xdf-slide"], [class*="AutoPlayErrorModal_"], [class*="Finish_modal"], [class*="TestEnd_modal"], [class*="Setting_modal"], [class*="Result_banner__"], [class*="style_speak__"] ~ [class*="style_footer__"], [class*="style_speak__"] [class*="style_footer__"], [class*="style_footer__"] > [class*="style_footer-warp__"]) { visibility: visible !important; pointer-events: auto !important; }
"""#

    private static let encodedFocusCSS: String = WebSharedJSON.jsStringLiteral(focusCSS)
    private static let scriptCache = OSAllocatedUnfairLock<[String: WKUserScript]>(uncheckedState: [:])

    private static func cachedUserScript(key: String, injectionTime: WKUserScriptInjectionTime, build: () -> String) -> WKUserScript {
        if let cached = scriptCache.withLockUnchecked({ $0[key] }) { return cached }
        let script = WKUserScript(source: build(), injectionTime: injectionTime, forMainFrameOnly: true)
        scriptCache.withLockUnchecked { $0[key] = script }
        return script
    }

    public static func makeStyleUserScript(initiallyEnabled: Bool) -> WKUserScript {
        cachedUserScript(key: "style:\(initiallyEnabled)", injectionTime: .atDocumentStart) {
            """
            (() => {
              "use strict";
              const host = String(window.location?.hostname || "").toLowerCase();
              if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return;
              const STYLE_ID = "\(styleElementId)";
              const CSS_TEXT = \(encodedFocusCSS);
              const INITIAL_ENABLED = \(initiallyEnabled ? "true" : "false");
              const applyStyle = () => {
                const root = document.documentElement;
                if (!root) return false;
                if (typeof window.__ieltsWbPureDesired !== "boolean") window.__ieltsWbPureDesired = INITIAL_ENABLED;
                root.classList.toggle("ielts-wb-pure", window.__ieltsWbPureDesired);
                let styleEl = document.getElementById(STYLE_ID);
                if (!styleEl) {
                  styleEl = Object.assign(document.createElement("style"), { id: STYLE_ID, type: "text/css" });
                  (document.head || root).appendChild(styleEl);
                }
                if (styleEl.textContent !== CSS_TEXT) styleEl.textContent = CSS_TEXT;
                return true;
              };
              if (!applyStyle()) document.addEventListener("DOMContentLoaded", applyStyle, { once: true });
            })();
            """
        }
    }

    public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {
        cachedUserScript(key: "observer:\(initiallyEnabled)", injectionTime: .atDocumentEnd) {
            let enabledLiteral = initiallyEnabled ? "true" : "false"
            return #"""
        (() => {
          "use strict";
          const host = String(window.location?.hostname || "").toLowerCase();
          if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return;
          if (window.__ieltsWorkbenchPurifierInstalled) {
            window.__ieltsWorkbenchSetPureMode?.(__INITIAL_ENABLED__);
            return;
          }
          window.__ieltsWorkbenchPurifierInstalled = true;

          const cls = (list) => list.map((s) => `[class*="${s}"]`).join(", ");
          const CRITICAL_PROTECTED_SELECTOR = [
            ".dxlogin-root", ".geetest_wind", ".geetest_panel", ".geetest_panel_box", ".geetest_panel_ghost", "[id*='xdf-slide']",
            cls([
              "dxlogin", "geetest_", "xdf-slide", "uverify", "AutoPlayErrorModal_", "Finish_modal", "TestEnd_modal",
              "Setting_modal", "Result_banner__", "style_answer-footer__", "ObjectiveQuestion_answer-footer__",
              "style_user-answer-footer__"
            ]),
            "[class*='style_speak__'] ~ [class*='style_footer__']",
            "[class*='style_speak__'] [class*='style_footer__']",
            "[class*='style_footer__'] > [class*='style_footer-warp__']"
          ].join(", ");
          const PROTECTED_SELECTOR = `${CRITICAL_PROTECTED_SELECTOR}, ${cls([
            "lyric-wrap", "stem-question", "answer-con", "question-item", "List_test-box__"
          ])}`;
          const MARKETING_NAV_LABELS = new Set(["课程", "资讯", "公开课", "选课中心"]);
          const SHARED_UPSELL = [
            "享无限解析", "开通VIP", "续费VIP", "升级VIP", "VIP尊享", "VIP专享", "VIP可免费查看", "开通VIP查看范文", "免费领PDF"
          ];
          const AI_CORRECT_PHRASES = [
            "AI批改", "ai批改", "AI写作批改", "AI精批", "写作AI精批", "写作 AI 精批",
            "AI写作陪练", "AI口语模考", "什么是AI批改", "查看AI批改报告", "AI报告",
            "AI批改中", "AI批改失败", "立即批改", "去批改", "购买更多批改次数", "剩余评分"
          ];
          const UPSELL_PHRASES = SHARED_UPSELL.concat([
            "购买VIP", "前往VIP中心", "尊享更多权益", "微信扫码添加",
            "专业教师1v1", "新东方雅思Pro", "下载App练习", "扫码下载手机版", "备考工具", "立即领取"
          ], AI_CORRECT_PHRASES);
          const MODAL_UPSELL_PHRASES = SHARED_UPSELL.concat([
            "购买更多批改次数", "微信扫码添加助教", "AI批改", "什么是AI批改", "我的批改次数", "提交批改",
            "写作批改提交成功", "AI批改中", "AI批改失败"
          ]);
          const DICTIONARY_POPUP_PHRASES = ["加入单词本", "加入生词本", "新东方雅思Pro", "扫码下载新东方", "查词结果"];
          const COLLECT_UPLOAD_LABELS = new Set(["收藏", "已收藏", "收藏句子", "取消收藏", "收藏本句", "加入生词本", "加入单词本"]);
          const LYRIC_COLLECT_CANDIDATE_SELECTOR = [
            cls(["collect", "star", "fav", "shoucang"]), '[title*="收藏"]', '[aria-label*="收藏"]', '[alt*="收藏"]',
            ...["lyric", "action", "operate"].flatMap((k) => [`[class*="${k}"] button`, `[class*="${k}"] [role="button"]`])
          ].join(", ");
          const PROMO_MODAL_CHILD_SELECTOR = cls([
            "VipQuickBuyModal_", "Result_pop-card__", "Result_free-modal__", "CorrectModalWrap_",
            "AiCorrectGuideModal_", "TeacherCorrectGuideModal_", "WriteScoreModal_", "UserCorrectTicketsModal_",
            "AiPurchase_", "TeacherPurchase_", "SubmitPanel_", "style_buyVipPop__"
          ]);
          const VIP_ANALYSIS_MARKER_SELECTOR = cls([
            "style_vip-mark__", "style_analysis-title-vip", "style_analysis-con-vip",
            "style_vip-card__", "style_vip-create__", "style_islogin__"
          ]);
          const PORTAL_HOST = 'body > div:not(#__next):not(.dxlogin-root):not([class*="geetest"]) > ';
          const SCOPED_STATIC_SELECTOR = [
            cls(["style_dictionary__", "style_dictionary-pop__", "style_dictionary-right__", "style_isDictionaryTop__",
              "style_dictionary-btn__", "style_dict-", "WriteScoreTextView_", "WriteScoreModal_",
              "UserCorrectTicketsModal_", "AiPurchase_", "TeacherPurchase_", "AiIntro_", "SubmitPanel_",
              "WritingButton_btn-start__", "WritingButton_btn-ai-correcting__", "WritingButton_btn-ai-failed__",
              "WritingButton_btn-teacher-correcting__", "WritingButton_btn-buy__", "WritingButton_count-badge__",
              "WritingButton_writing-analysis__", "WritingButton_loading-bg__", "Question_pigai-tips__",
              "style_title-action__", "style_correct-btn-wrap__", "style_correctBtn__", "style_remaining__",
              "style_correct-fail__"]),
            '[class*="style_writing-btn__"][class*="style_isAiCorrect__"]',
            'a[href*="/ielts/write/score"]', 'a[href*="aiWritingCorrect"]', 'a[href*="aiCorrect"]',
            ...["style_control__", "style_note__", "style_mask__"].map((c) => `${PORTAL_HOST}[class*="${c}"]`),
            ".style_control__R6Au8, .style_mask__JizDr, .style_note__8_QYk, .style_mask__rrg9H, .style_control__pDWPw, .style_mask__vbtAu"
          ].join(", ");
          const VIP_IMG_SELECTOR = 'img[src*="vip-0"], img[src*="vip_"], img[alt*="VIP"], img[alt*="vip"], img[alt*="会员"]';
          const UPSELL_SELECTOR = 'a, button, [role="button"], [class*="vip-label"], [class*="vip-btn"], [class*="advert"]';
          const AI_CORRECT_ENTRY_SELECTOR = [
            'a', 'button', '[role="button"]',
            cls(["WriteScoreTextView_", "style_correct-btn-wrap__", "style_correctBtn__", "style_correct-fail__",
              "style_remaining__", "liuxue-button", "Result_btn-left", "table-jump", "answer-frame-nav"]),
            '[class*="WritingButton_writing-btn__"] > span',
            '[class*="Result_writing-btn__"] > span',
            '[class*="style_writing-btn__"] > span',
            '[class*="my-answer-title"] > div', '[class*="my-answer-title"] > span',
            '[class*="title-right"] span', '[class*="title-action"] span'
          ].join(", ");
          const AI_CORRECT_CONTENT_PROTECTED_SELECTOR = `${CRITICAL_PROTECTED_SELECTOR}, ${cls([
            "lyric-wrap", "stem-question", "answer-con", "text-box", "passage"
          ])}`;
          const AI_CORRECT_CONTAINER_GUARD_SELECTOR = cls([
            "question-item", "List_test-box__", "my-answer-list", "my-answer-title", "my-answer-warp",
            "write-main", "speak-main", "WritingButton_writing-btn__", "Result_writing-btn__"
          ]);
          const AI_CORRECT_TEXT_RE = /ai\s*(?:写作|作文|口语)?\s*(?:批改|精批|报告|陪练|模考)/i;
          const SWIPER_SELECTOR = '.swiper[class*="style_advert-carousel__"], .swiper[class*="style_banner__"]';
          const COURSE_DESC_SELECTOR = '[class*="style_course-desc__"], [class*="style_course-price__"]';
          const WARP_SELECTOR = '[class*="style_warp__"][class*="style_ielts__"]';
          const NAV_LI_SELECTOR = '[class*="style_nav-menu-wrap__"] li';
          const ANSWER_SEARCH_SELECTOR = '[class*="style_answer-search__"]';
          const MODAL_SELECTOR = '.ant-modal-root, [class*="style_modal-wrap__"]';
          const NAV_TIP_SELECTOR = '[class*="style_nav-item-tip__"]';
          const POPOVER_SELECTOR = ".ant-popover";
          const SHARED_CLUTTER_SELECTOR = Array.from(new Set([
            WARP_SELECTOR, NAV_LI_SELECTOR, COURSE_DESC_SELECTOR, VIP_IMG_SELECTOR,
            SCOPED_STATIC_SELECTOR, UPSELL_SELECTOR, AI_CORRECT_ENTRY_SELECTOR,
            ANSWER_SEARCH_SELECTOR, MODAL_SELECTOR, NAV_TIP_SELECTOR, POPOVER_SELECTOR
          ].join(", ").split(",").map((s) => s.trim()).filter(Boolean))).join(", ");
          const SHARED_ANCESTOR_SELECTOR = [WARP_SELECTOR, ANSWER_SEARCH_SELECTOR, MODAL_SELECTOR, POPOVER_SELECTOR].join(", ");
          const LYRIC_SCOPE_SELECTOR = '[class*="lyric-wrap"], [class*="lyric-list"]';
          const ANSWER_WARP_SELECTOR = '[class*="style_answer-warp__"]';
          const RESULT_LEFT_SELECTOR = ".result-left";
          const ANALYSIS_SELECTOR = '[class*="style_analysis__"]';
          const ANSWER_CON_SELECTOR = '[class*="style_answer-con__"]';
          const TOP_BAR_TOOL_SELECTOR = '[class*="style_top-bar__"] [class*="style_tools__"] > div';
          const NON_CATALOG_CLUTTER_SELECTOR = [
            LYRIC_SCOPE_SELECTOR, ANSWER_WARP_SELECTOR, RESULT_LEFT_SELECTOR,
            ANALYSIS_SELECTOR, ANSWER_CON_SELECTOR, TOP_BAR_TOOL_SELECTOR
          ].join(", ");
          const ALL_ANCESTOR_SELECTOR = [
            SHARED_ANCESTOR_SELECTOR, LYRIC_SCOPE_SELECTOR, ANSWER_WARP_SELECTOR,
            RESULT_LEFT_SELECTOR, ANALYSIS_SELECTOR, ANSWER_CON_SELECTOR
          ].join(", ");
          const PENDING_ROOTS_FULL_SCAN_CAP = 10;
          const RE_WS = /\s+/g;
          const RE_FRESHNESS = /\d+\s*[-–~至]\s*\d+\s*月|\d+\s*月\s*\d+\s*日/;
          const RE_LYRIC_SAFE = /play|pause|audio|sound|volume|speed|rate|loop|repeat|seek|prev|next|progress|slider|translate|caption|subtit/;
          const RE_LYRIC_COLLECT = /collect|shoucang|star[-_](?:icon|btn)|favorite|favourit|bookmark|\bstar\b|_star__|star__|icon[-_]star/;
          const IGNORED_LEAF_MUTATION_RE =
            /(?:^|[\s_-])(?:time|timer|clock|countdown|count|progress|duration|sec|minute)(?:$|[\s_-]|__)/i;
          const IGNORED_MUTATION_TAGS = new Set(["SCRIPT", "STYLE", "LINK", "META", "NOSCRIPT", "BR", "HR"]);

          window.addEventListener("contextmenu", (event) => {
            if (!window.__ieltsWbPureDesired) return;
            const el = event.target?.nodeType === 1 ? event.target : event.target?.parentElement;
            if (el?.closest?.('#highlightNote-wrap, [class*="style_highlightNote-wrap__"]')) event.stopImmediatePropagation();
          }, true);

          const inspectedNodes = new WeakSet();
          const inspectedAiNodes = new WeakSet();
          const inspectedLyricNodes = new WeakSet();
          const settledSharedNodes = new WeakSet();
          const autoSwitchedTabs = new WeakSet();
          const pendingRoots = new Set();
          const pausedSwipers = new Set();
          const stats = {
            observerCallbacks: 0, fullScans: 0, incrementalScans: 0, totalRuns: 0, lastRunMs: 0, totalRunMs: 0, lastRootCount: 0,
            clutterMarked: 0, aiCorrectMarked: 0, modalsHidden: 0, tabsAutoSwitched: 0,
            errors: 0, lastError: ""
          };
          window.__ieltsWbPurifierStats = stats;
          window.__ieltsWorkbenchGetPurifierStats = () => ({ ...stats });
          const recordPurifierError = (stage, err) => {
            stats.errors += 1;
            const rawMsg = err && typeof err === "object" && err.message ? String(err.message) : String(err || "");
            const cleanMsg = rawMsg.replace(RE_WS, " ").trim().slice(0, 120);
            stats.lastError = cleanMsg ? `${stage}:${cleanMsg}` : String(stage || "unknown");
          };

          const state = {
            lastPath: "", flushTimer: 0, fullScan: false, rescanVisible: false, scannedPath: false, lastMode: null, attached: false
          };
          const CLUTTER_ATTR = "data-ielts-wb-clutter";
          const getCurrentPath = () => String(window.location?.pathname || "").toLowerCase();
          const normText = (el) => (el?.textContent || "").replace(RE_WS, " ").trim();
          const isClutter = (el) => el?.getAttribute?.(CLUTTER_ATTR) === "1";
          const clearClutter = (el) => { if (isClutter(el)) el.removeAttribute(CLUTTER_ATTR); };
          const isProtectedBy = (el, sel) => !el || el.nodeType !== 1 || Boolean(el.closest(sel));
          const containsAny = (text, phrases) => Boolean(text) && phrases.some((p) => text.includes(p));
          const isDocHidden = () => typeof document !== "undefined" && document?.visibilityState === "hidden";
          const markClutter = (el, scoped) => {
            if (el && !isClutter(el) && !isProtectedBy(el, scoped ? CRITICAL_PROTECTED_SELECTOR : PROTECTED_SELECTOR)) {
              el.setAttribute(CLUTTER_ATTR, "1");
              stats.clutterMarked += 1;
              return true;
            }
            return false;
          };

          function collectMatches(root, selector) {
            if (!root || root.nodeType !== 1) return [];
            const results = [];
            try {
              if (root.matches?.(selector)) results.push(root);
              if (root.childElementCount !== 0 && typeof root.querySelectorAll === "function") {
                for (const item of root.querySelectorAll(selector)) results.push(item);
              }
            } catch (err) { recordPurifierError("collect_matches", err); }
            return results;
          }

          const isFreshnessTip = (el, path) => {
            if (path.includes("/ielts/practice/practical")) return true;
            const text = normText(el);
            return Boolean(text) && (containsAny(text, ["更新至", "新题", "当季"]) || RE_FRESHNESS.test(text));
          };

          function isLyricCollectButton(el) {
            if (!el || el.nodeType !== 1 || el.childElementCount > 4) return false;
            const rawText = el.textContent || "";
            const text = rawText.length <= 48 ? rawText.replace(RE_WS, " ").trim() : "";
            if (rawText.length > 48 || text.length > 16) return false;
            const clsName = typeof el.className === "string" ? el.className : String(el.getAttribute?.("class") || "");
            const title = String(
              el.getAttribute?.("title") || el.getAttribute?.("aria-label") || el.getAttribute?.("alt") || el.getAttribute?.("data-action") || ""
            );
            const desc = `${clsName} ${title} ${el.getAttribute?.("src") || ""}`.toLowerCase();
            if (
              RE_LYRIC_SAFE.test(`${desc} ${text.toLowerCase()}`) ||
              containsAny(text, ["播放", "暂停", "倍速", "循环", "单句", "原文", "译文", "跟读", "听写"])
            ) return false;
            const match = COLLECT_UPLOAD_LABELS.has(text) ||
              RE_LYRIC_COLLECT.test(desc) ||
              containsAny(title, ["收藏", "生词本", "精听本", "单词本"]);
            return match && !el.querySelector?.("audio, video, input, textarea, p") && !isProtectedBy(el, CRITICAL_PROTECTED_SELECTOR);
          }

          const isAiCorrectEntry = (el) => {
            if (!el || el.nodeType !== 1 || el.childElementCount > 4) return false;
            const raw = el.textContent || "";
            const text = raw.length > 0 && raw.length <= 120 ? raw.replace(RE_WS, " ").trim() : "";
            if (!text || text.length > 40) return false;
            if (!containsAny(text, AI_CORRECT_PHRASES) && !AI_CORRECT_TEXT_RE.test(text)) return false;
            if (el.matches?.(AI_CORRECT_CONTAINER_GUARD_SELECTOR)) return false;
            if (isProtectedBy(el, AI_CORRECT_CONTENT_PROTECTED_SELECTOR)) return false;
            return !el.querySelector?.('[class*="question-item"], [class*="stem-question"], [class*="text-box"], [class*="answer-con"], audio, video, input, textarea');
          };

          function tagClutter(roots) {
            if (!window.__ieltsWbPureDesired || !document.body) return;
            const docBody = document.body;
            const scanRoots = Array.isArray(roots) ? roots : [docBody];
            if (!scanRoots.length) return;
            const t0 = typeof performance !== "undefined" && typeof performance.now === "function" ? performance.now() : 0;
            const path = getCurrentPath();
            const isCatalog = path === "/ielts/practice" || path.startsWith("/ielts/practice/");
            const isLyric = path.includes("/listen/lyric");
            const isWriteResult = path.includes("/ielts/write/result") || path.includes("/analysis/write");
            const isFullScan = scanRoots.length === 1 && scanRoots[0] === docBody;
            const seenByKey = Object.create(null);
            const runOnce = (key, el, fn) => {
              const seen = (seenByKey[key] ||= new Set());
              if (seen.has(el)) return;
              seen.add(el);
              fn(el);
            };
            const handleWarp = (warp) => {
              if (!isClutter(warp) && warp.querySelector('.zixun, [class*="style_consult__"]')) markClutter(warp);
            };
            const handleAnswerSearch = (bar) => {
              if (!isClutter(bar) && bar.querySelector('[class*="style_correct-status-btn__"]') && markClutter(bar, true)) {
                stats.aiCorrectMarked += 1;
              }
            };
            const handleModal = (modal) => {
              const hasPromo = Boolean(modal.matches?.(PROMO_MODAL_CHILD_SELECTOR) || modal.querySelector(PROMO_MODAL_CHILD_SELECTOR)) ||
                containsAny((modal.textContent || "").slice(0, 600), MODAL_UPSELL_PHRASES);
              if (!hasPromo) return;
              if (isProtectedBy(modal, PROTECTED_SELECTOR) || modal.querySelector(PROTECTED_SELECTOR)) {
                clearClutter(modal);
                return;
              }
              if (markClutter(modal)) stats.modalsHidden += 1;
              const parent = modal.parentElement;
              if (parent && parent.parentElement === docBody && parent.id !== "__next") {
                const mask = parent.querySelector('[class*="style_modal-mask__"]');
                if (mask && !isProtectedBy(mask, CRITICAL_PROTECTED_SELECTOR)) markClutter(mask, true);
              }
            };
            const handlePopover = (pop) => {
              if (!isClutter(pop) && (pop.querySelector('[class*="style_dictionary"], [class*="style_dict-"]') ||
                containsAny((pop.textContent || "").slice(0, 300), DICTIONARY_POPUP_PHRASES))) markClutter(pop, true);
            };
            const handleAnswerWarp = (bar) => {
              let vipTab = null;
              let myTab = null;
              for (const nav of bar.querySelectorAll('[class*="style_answer-frame-nav__"]')) {
                const label = (nav.textContent || "").replace(RE_WS, "").trim();
                if (label === "高分范文" || containsAny(label, AI_CORRECT_PHRASES) || AI_CORRECT_TEXT_RE.test(label)) markClutter((vipTab = nav));
                else if (label === "我的作答") myTab = nav;
              }
              if (vipTab && String(vipTab.className || "").includes("style_active__") && myTab && !autoSwitchedTabs.has(myTab)) {
                autoSwitchedTabs.add(myTab);
                const targetTab = myTab;
                window.setTimeout(() => {
                  if (window.__ieltsWbPureDesired && targetTab.isConnected) {
                    try { targetTab.click(); stats.tabsAutoSwitched += 1; } catch (err) { recordPurifierError("auto_switch_tab", err); }
                  }
                }, 0);
              }
            };
            const handleResultLeft = (leftEl) => {
              if (leftEl.querySelector('[class*="style_my-answer-list__"]')) leftEl.removeAttribute("data-ielts-wb-empty-left");
              else if (!isWriteResult || leftEl.querySelector('[class*="style_no-answer-box__"], [class*="style_no-login-warp__"]')) {
                leftEl.setAttribute("data-ielts-wb-empty-left", "1");
              }
            };
            const handleAnalysis = (el) => {
              if (el.querySelector(VIP_ANALYSIS_MARKER_SELECTOR)) markClutter(el, true);
            };
            const handleAnswerCon = (el) => {
              if (el.querySelector('[class*="style_answer-list__"]')) clearClutter(el);
              else if (el.querySelector('[class*="style_analysis__"][data-ielts-wb-clutter="1"]')) markClutter(el, true);
            };

            try {
              pruneDetachedSwipers();
              for (const root of scanRoots) {
                if (!root || root.nodeType !== 1 || !root.isConnected || isClutter(root)) continue;
                const isDocBody = root === docBody;
                let insideLyric = false;
                const answerCons = [];
                const queueAnswerCon = (el) => answerCons.push(el);

                for (const sw of collectMatches(root, SWIPER_SELECTOR)) {
                  try {
                    const ap = sw.isConnected && sw.swiper?.autoplay;
                    if (typeof ap?.stop === "function" && ap.running !== false) {
                      ap.stop();
                      pausedSwipers.add(sw);
                    }
                  } catch (err) { recordPurifierError("pause_swiper", err); }
                }
                stats.pausedSwipersCount = pausedSwipers.size;

                if (!isDocBody) {
                  const ancSel = isCatalog ? SHARED_ANCESTOR_SELECTOR : ALL_ANCESTOR_SELECTOR;
                  for (let anc = root.parentElement?.closest?.(ancSel); anc; anc = anc.parentElement?.closest?.(ancSel)) {
                    if (anc.matches?.(WARP_SELECTOR)) runOnce("w", anc, handleWarp);
                    if (anc.matches?.(ANSWER_SEARCH_SELECTOR)) runOnce("as", anc, handleAnswerSearch);
                    if (anc.matches?.(MODAL_SELECTOR)) runOnce("m", anc, handleModal);
                    if (anc.matches?.(POPOVER_SELECTOR)) runOnce("p", anc, handlePopover);
                    if (!isCatalog) {
                      if (anc.matches?.(LYRIC_SCOPE_SELECTOR)) insideLyric = true;
                      if (anc.matches?.(ANSWER_WARP_SELECTOR)) runOnce("aw", anc, handleAnswerWarp);
                      if (anc.matches?.(RESULT_LEFT_SELECTOR)) runOnce("l", anc, handleResultLeft);
                      if (anc.matches?.(ANALYSIS_SELECTOR)) runOnce("a", anc, handleAnalysis);
                      if (anc.matches?.(ANSWER_CON_SELECTOR)) runOnce("c", anc, queueAnswerCon);
                    }
                  }
                }

                for (const node of collectMatches(root, SHARED_CLUTTER_SELECTOR)) {
                  if (settledSharedNodes.has(node)) continue;
                  let dynamicNode = false;
                  if (!isClutter(node) && node.matches?.(WARP_SELECTOR)) {
                    runOnce("w", node, handleWarp);
                    if (!isClutter(node)) dynamicNode = true;
                  }
                  if (!isClutter(node) && node.tagName === "LI" && node.matches?.(NAV_LI_SELECTOR)) {
                    const lbl = (node.querySelector('[class*="style_nav-label__"], a')?.textContent || "").trim();
                    if (MARKETING_NAV_LABELS.has(lbl)) markClutter(node);
                    else dynamicNode = true;
                  }
                  if (node.matches?.(COURSE_DESC_SELECTOR)) {
                    dynamicNode = true;
                    markClutter(node.closest('[class*="course"]') || node.parentElement);
                  }
                  if (!isClutter(node) && node.tagName === "IMG" && node.matches?.(VIP_IMG_SELECTOR)) markClutter(node);
                  if (!isClutter(node) && node.matches?.(SCOPED_STATIC_SELECTOR)) markClutter(node, true);
                  if (!inspectedNodes.has(node) && !isClutter(node) && node.matches?.(UPSELL_SELECTOR)) {
                    inspectedNodes.add(node);
                    const raw = node.childElementCount <= 3 ? node.textContent || "" : "";
                    const text = raw.length > 0 && raw.length <= 160 ? raw.replace(RE_WS, " ").trim() : "";
                    if (text.length > 0 && text.length <= 48 && containsAny(text, UPSELL_PHRASES)) markClutter(node);
                  }
                  if (!inspectedAiNodes.has(node) && !isClutter(node) && node.matches?.(AI_CORRECT_ENTRY_SELECTOR)) {
                    inspectedAiNodes.add(node);
                    if (isAiCorrectEntry(node) && markClutter(node, true)) stats.aiCorrectMarked += 1;
                  }
                  if (!isClutter(node) && node.matches?.(ANSWER_SEARCH_SELECTOR)) {
                    runOnce("as", node, handleAnswerSearch);
                    if (!isClutter(node)) dynamicNode = true;
                  }
                  if (node.matches?.(MODAL_SELECTOR)) {
                    dynamicNode = true;
                    runOnce("m", node, handleModal);
                  }
                  if (node.matches?.(NAV_TIP_SELECTOR)) {
                    dynamicNode = true;
                    isFreshnessTip(node, path) ? clearClutter(node) : markClutter(node);
                  }
                  if (!isClutter(node) && node.matches?.(POPOVER_SELECTOR)) {
                    runOnce("p", node, handlePopover);
                    if (!isClutter(node)) dynamicNode = true;
                  }
                  if (!dynamicNode) settledSharedNodes.add(node);
                }

                if (isCatalog) continue;
                const lyricScopes = isLyric || insideLyric ? [root] : [];
                for (const node of collectMatches(root, NON_CATALOG_CLUTTER_SELECTOR)) {
                  if (!isLyric && !insideLyric && node.matches?.(LYRIC_SCOPE_SELECTOR)) lyricScopes.push(node);
                  if (node.matches?.(ANSWER_WARP_SELECTOR)) runOnce("aw", node, handleAnswerWarp);
                  if (node.matches?.(RESULT_LEFT_SELECTOR)) runOnce("l", node, handleResultLeft);
                  if (node.matches?.(ANALYSIS_SELECTOR)) runOnce("a", node, handleAnalysis);
                  if (node.matches?.(ANSWER_CON_SELECTOR)) runOnce("c", node, queueAnswerCon);
                  if (node.tagName === "DIV" && node.matches?.(TOP_BAR_TOOL_SELECTOR)) {
                    if (!isClutter(node) && containsAny(normText(node), ["下载App", "扫码下载"])) markClutter(node, true);
                  }
                }
                for (const el of answerCons) handleAnswerCon(el);
                for (const scope of lyricScopes) {
                  for (const ctrl of collectMatches(scope, LYRIC_COLLECT_CANDIDATE_SELECTOR)) {
                    if (inspectedLyricNodes.has(ctrl)) continue;
                    inspectedLyricNodes.add(ctrl);
                    if (!isLyricCollectButton(ctrl)) continue;
                    const pBtn = ctrl.closest?.('button, [role="button"]');
                    markClutter(pBtn && pBtn !== ctrl && isLyricCollectButton(pBtn) ? pBtn : ctrl, true);
                  }
                }
              }
            } catch (err) { recordPurifierError("tag_clutter", err); }

            if (t0 > 0) stats.totalRunMs += (stats.lastRunMs = performance.now() - t0);
            stats.totalRuns += 1;
            stats.lastRootCount = scanRoots.length;
            stats[isFullScan ? "fullScans" : "incrementalScans"] += 1;
          }

          function pruneDetachedSwipers() {
            pausedSwipers.forEach((sw) => { if (!sw || sw.isConnected === false) pausedSwipers.delete(sw); });
            return (stats.pausedSwipersCount = pausedSwipers.size);
          }
          const cancelPendingFlush = () => {
            if (state.flushTimer) window.clearTimeout(state.flushTimer);
            state.flushTimer = 0;
          };
          const resetPendingScan = (deferVisible = false) => {
            cancelPendingFlush();
            state.fullScan = false;
            state.rescanVisible = deferVisible;
            pendingRoots.clear();
          };

          function runFullScan() {
            pruneDetachedSwipers();
            if (!window.__ieltsWbPureDesired || !document.body) return;
            resetPendingScan(false);
            if (isDocHidden()) return resetPendingScan(true);
            state.lastPath = getCurrentPath();
            state.scannedPath = true;
            tagClutter([document.body]);
          }

          function flushPending() {
            state.flushTimer = 0;
            pruneDetachedSwipers();
            if (!window.__ieltsWbPureDesired) return resetPendingScan(false);
            if (isDocHidden()) return resetPendingScan(true);
            if (state.fullScan || getCurrentPath() !== state.lastPath) return runFullScan();
            if (!pendingRoots.size) return;
            const roots = [];
            pendingRoots.forEach((node) => {
              if (!node?.isConnected) return;
              for (let p = node.parentElement; p; p = p.parentElement) if (pendingRoots.has(p)) return;
              roots.push(node);
            });
            pendingRoots.clear();
            if (roots.length) tagClutter(roots);
          }

          function scheduleFlush() {
            if (!window.__ieltsWbPureDesired || state.flushTimer) return;
            if (isDocHidden()) return resetPendingScan(true);
            state.flushTimer = window.setTimeout(flushPending, 150);
          }

          const isIgnoredTransientLeafMutation = (node) =>
            !node || node.nodeType !== 1 || IGNORED_MUTATION_TAGS.has(String(node.tagName || "").toUpperCase()) || isClutter(node) ||
            Boolean(node.parentElement?.closest?.('[data-ielts-wb-clutter="1"]')) ||
            (node.childElementCount === 0 && typeof node.className === "string" && IGNORED_LEAF_MUTATION_RE.test(node.className));

          const hasPendingAncestor = (node) => {
            if (!pendingRoots.size) return false;
            for (let p = node.parentElement; p; p = p.parentElement) {
              if (pendingRoots.has(p)) return true;
            }
            return false;
          };

          function onPurifierMutations(records) {
            if (!window.__ieltsWbPureDesired) return;
            stats.observerCallbacks += 1;
            if (isDocHidden()) return resetPendingScan(true);
            if (getCurrentPath() !== state.lastPath) {
              pruneDetachedSwipers();
              state.fullScan = true;
              pendingRoots.clear();
              return scheduleFlush();
            }
            if (state.fullScan) return scheduleFlush();
            let addedAny = false;
            for (const rec of records) {
              for (const node of rec.addedNodes || []) {
                if (node?.nodeType !== 1) continue;
                if (pendingRoots.has(node) || hasPendingAncestor(node)) continue;
                if (isIgnoredTransientLeafMutation(node)) continue;
                addedAny = true;
                if (pendingRoots.size >= PENDING_ROOTS_FULL_SCAN_CAP) {
                  state.fullScan = true;
                  pendingRoots.clear();
                  return scheduleFlush();
                }
                pendingRoots.add(node);
              }
            }
            if (addedAny) scheduleFlush();
          }

          function setPurifierObserverAttached(attach) {
            if (state.attached === attach) return;
            state.attached = attach;
            const shared = window.__ieltsWorkbenchDomObserver;
            if (attach) {
              if (typeof shared?.subscribeBodySubtree === "function") shared.subscribeBodySubtree("purifier", onPurifierMutations);
              else (window.__ieltsWbPendingDomSubscribers ||= []).push({ id: "purifier", callback: onPurifierMutations });
              return;
            }
            shared?.unsubscribeBodySubtree?.("purifier");
            if (Array.isArray(window.__ieltsWbPendingDomSubscribers)) {
              window.__ieltsWbPendingDomSubscribers = window.__ieltsWbPendingDomSubscribers.filter((x) => !x || x.id !== "purifier");
            }
          }

          window.__ieltsWorkbenchSetPureMode = function (enabled) {
            const flag = Boolean(enabled);
            const prev = state.lastMode;
            state.lastMode = flag;
            window.__ieltsWbPureDesired = flag;
            document.documentElement?.classList.toggle("ielts-wb-pure", flag);
            setPurifierObserverAttached(flag);
            if (flag) {
              if (prev === true && state.scannedPath && getCurrentPath() === state.lastPath && !state.rescanVisible) {
                return void pruneDetachedSwipers();
              }
              return runFullScan();
            }
            resetPendingScan(false);
            pausedSwipers.forEach((sw) => { try { if (sw?.isConnected) sw.swiper?.autoplay?.start?.(); } catch (err) { recordPurifierError("resume_swiper", err); } });
            pausedSwipers.clear();
            stats.pausedSwipersCount = 0;
          };

          window.__ieltsWorkbenchPrunePurifierCaches = pruneDetachedSwipers;

          document.addEventListener("visibilitychange", () => {
            if (!window.__ieltsWbPureDesired) return;
            if (isDocHidden()) return cancelPendingFlush();
            if (state.rescanVisible || getCurrentPath() !== state.lastPath) runFullScan();
            else if (pendingRoots.size) scheduleFlush();
          });

          window.__ieltsWorkbenchSetPureMode(
            typeof window.__ieltsWbPureDesired === "boolean" ? window.__ieltsWbPureDesired : __INITIAL_ENABLED__
          );
          const rescanOnReady = (forceRescan = false) => {
            if (!window.__ieltsWbPureDesired) return;
            setPurifierObserverAttached(true);
            if (
              !forceRescan &&
              state.scannedPath &&
              getCurrentPath() === state.lastPath &&
              !state.rescanVisible &&
              !state.fullScan &&
              pendingRoots.size === 0
            ) {
              return;
            }
            runFullScan();
          };
          if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", () => rescanOnReady(false), { once: true });
          if (document.readyState !== "complete") window.addEventListener("load", () => rescanOnReady(true), { once: true });
        })();
        """#.replacingOccurrences(of: "__INITIAL_ENABLED__", with: enabledLiteral)
        }
    }

    static func logPurifierScriptError(_ detail: String) {
        logger.warning("KoolearnPurifier script error: \(ObsSanitizer.sanitizeText(detail, maxLength: 200), privacy: .public)")
    }

    static func togglePureModeJS(enabled: Bool) -> String {
        let flag = enabled ? "true" : "false"
        return """
        (() => {
          const host = String(window.location?.hostname || "").toLowerCase();
          if (host !== "ielts.koolearn.com" && host !== "liuxue.koolearn.com") return false;
          window.__ieltsWbPureDesired = \(flag);
          if (typeof window.__ieltsWorkbenchSetPureMode === "function") window.__ieltsWorkbenchSetPureMode(\(flag));
          else document.documentElement?.classList.toggle("ielts-wb-pure", \(flag));
          return true;
        })();
        """
    }
}
