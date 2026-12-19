import 'package:aicove_flutter/src/ui/shared/widgets/moe_page_scaffold.dart';
import 'package:flutter/material.dart';

import '../../../../ui/theme/tokens.dart';
import '../../../../ui/shared/widgets/moe_app_bar.dart';
import '../../../../ui/shared/widgets/list/moe_settings_group.dart';
import '../../../../ui/shared/widgets/list/moe_settings_row.dart';
import '../../../../ui/shared/animations/parallax_slide_page_route.dart';
import '../../settings/pages/log_viewer_page.dart';
import 'contact_context_page.dart';
import '../../backup/pages/data_management_page.dart';
import '../../../../features/chat/data/enhanced_dialogue_service.dart'
    show kEnhancedRegenerateAvailable;
import 'enhanced_dialogue_page.dart';
import 'call_flow_management_page.dart';
import 'message_segmentation_debug_page.dart';
import 'debug_other_tools_page.dart';
import '../../../../ui/shared/widgets/moe_scroll_edge.dart';

/// 调试中心 - 整合日志、角色完整上下文、同步备份，低频工具收进「其他」
class DebugCenterPage extends StatelessWidget {
  const DebugCenterPage({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = context.moeColors;

    return MoePageScaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: colors.surface,
      appBar: const MoeAppBar(title: '调试中心', showBackButton: true),
      body: MoeSettingsContent(
        child: Builder(
          builder: (context) => ListView(
            padding: moeUnderBarPadding(
              context,
              const EdgeInsets.symmetric(vertical: 16),
            ),
            children: [
              MoeSettingsGroup(
                children: [
                  MoeSettingsRow(
                    label: '用量与日志',
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(
                        page: const LogViewerPage(
                          initialSection: LogCenterSection.billing,
                        ),
                      ),
                    ),
                  ),
                  MoeSettingsRow(
                    label: ContactContextListPage.title,
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(
                        page: const ContactContextListPage(),
                      ),
                    ),
                  ),
                  if (kEnhancedRegenerateAvailable)
                    MoeSettingsRow(
                      label: '增强对话',
                      onTap: () => Navigator.of(context).push(
                        ParallaxSlidePageRoute(
                          page: const EnhancedDialoguePage(),
                        ),
                      ),
                    ),
                  MoeSettingsRow(
                    label: '调用超时管理',
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(
                        page: const CallFlowManagementPage(),
                      ),
                    ),
                  ),
                  MoeSettingsRow(
                    label: '消息分段',
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(
                        page: const MessageSegmentationDebugPage(),
                      ),
                    ),
                  ),
                  MoeSettingsRow(
                    label: DataManagementPage.title,
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(page: const DataManagementPage()),
                    ),
                  ),
                  MoeSettingsRow(
                    label: DebugOtherToolsPage.title,
                    onTap: () => Navigator.of(context).push(
                      ParallaxSlidePageRoute(page: const DebugOtherToolsPage()),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
