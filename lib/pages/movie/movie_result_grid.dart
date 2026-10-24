import 'package:flutter/material.dart';
import 'package:perzutv/bean/card/network_img_layer.dart';
import 'package:perzutv/modules/movie/movie_item.dart';
import 'package:perzutv/services/movie/movie_source_manager.dart';
import 'package:perzutv/services/storage/storage.dart';

/// 搜索结果网格。
///
/// 用 [SliverGridDelegateWithMaxCrossAxisExtent] 而不是固定列数：
/// 窗口宽度从手机竖屏到桌面横屏跨得很厉害，固定列数在某一端一定难看。
class MovieResultGrid extends StatelessWidget {
  const MovieResultGrid({
    super.key,
    required this.items,
    required this.onTap,
  });

  final List<MovieSearchItem> items;
  final ValueChanged<MovieSearchItem> onTap;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 168,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.52,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) => MovieResultCard(
        item: items[index],
        onTap: () => onTap(items[index]),
      ),
    );
  }
}

/// 单张结果卡片：海报 + 标题 + 源标签 + 年份/备注。
class MovieResultCard extends StatelessWidget {
  const MovieResultCard({super.key, required this.item, required this.onTap});

  final MovieSearchItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: _poster(context)),
          const SizedBox(height: 6),
          Text(
            item.name,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            _subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  String get _subtitle {
    final parts = <String>[];
    if (item.year.isNotEmpty) parts.add(item.year);
    if (item.remarks.isNotEmpty) parts.add(item.remarks);
    // 评分是否显示由「界面设置 → 显示评分」控制。
    // 注意：这个开关此前没有任何 UI 消费，属于死设置 —— 现在接上了。
    if (item.scoreValue != null &&
        GStorage.getSetting(SettingsKeys.showRating)) {
      parts.add('${item.score}分');
    }
    return parts.join(' · ');
  }

  Widget _poster(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const radius = BorderRadius.all(Radius.circular(10));

    // 高画质源的角标换成金色并缀「· 高清」。
    //
    // 措辞故意用「高清」而不是「高画质」：它修饰的是**这个源**（倾向于给高码率），
    // 不是对**这一条**的画质承诺。内置源实测里只有光速资源是稳定 1080p，
    // 最大资源 3/6 部、非凡资源 2/6 部能到 1080p，标「高画质」会造成误导
    // （见 builtin_movie_sources.dart 的实测备注）。
    final isHighQualitySource =
        MovieSourceManager.byKey(item.sourceKey)?.highQuality ?? false;

    return ClipRRect(
      borderRadius: radius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 必须传真实尺寸：NetworkImgLayer 内部会做
          // `(尺寸 * devicePixelRatio).round()` 来算解码缓存，
          // 传 double.infinity 会直接抛 UnsupportedError。
          LayoutBuilder(
            builder: (context, constraints) => NetworkImgLayer(
              src: item.pic,
              width: constraints.maxWidth,
              height: constraints.maxHeight,
              fit: BoxFit.cover,
              borderRadius: radius,
            ),
          ),
          // 源标签：多源是这套方案的核心价值，用户得一眼看出这条来自哪个源
          Positioned(
            left: 4,
            top: 4,
            child: _badge(
              context,
              text: isHighQualitySource
                  ? '${item.sourceName} · 高清'
                  : item.sourceName,
              background: isHighQualitySource
                  // 固定琥珀金，不走 colorScheme：动态取色主题下 tertiary 之类的
                  // 颜色不保证是"优质"的语义，而金色是通用的。
                  ? const Color(0xFFF5A623)
                  : colorScheme.primary,
              foreground: isHighQualitySource
                  ? const Color(0xFF2B1A00)
                  : colorScheme.onPrimary,
            ),
          ),
          if (item.isAdult)
            Positioned(
              right: 4,
              top: 4,
              child: _badge(
                context,
                text: '18+',
                background: colorScheme.errorContainer,
                foreground: colorScheme.onErrorContainer,
              ),
            ),
        ],
      ),
    );
  }

  Widget _badge(
    BuildContext context, {
    required String text,
    required Color background,
    required Color foreground,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(6),
      ),
      // 限宽 + 省略号：源名是用户可自定义的，高画质源还会再缀上「· 高清」，
      // 长名字（如「某某影视资源站」）不限制会撑破角标、压到封面上。
      constraints: const BoxConstraints(maxWidth: 140),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10,
          height: 1.3,
          fontWeight: FontWeight.w600,
          color: foreground,
        ),
      ),
    );
  }
}
