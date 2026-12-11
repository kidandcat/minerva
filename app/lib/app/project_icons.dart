import 'package:flutter/material.dart';

import '../projects/project_icon.dart';

/// Maps curated project icon names ([ProjectIcon]) to Material icons for `ProjectCard`.
abstract final class ProjectIcons {
  static const Map<String, IconData> icons = {
    'folder': Icons.folder_outlined,
    'phone': Icons.smartphone_rounded,
    'game': Icons.sports_esports_rounded,
    'code': Icons.code_rounded,
    'web': Icons.language_rounded,
    'receipt': Icons.receipt_long_rounded,
    'home': Icons.home_rounded,
    'health': Icons.favorite_rounded,
    'hardware': Icons.memory_rounded,
    'school': Icons.school_rounded,
    'business': Icons.business_center_rounded,
    'rocket': Icons.rocket_launch_rounded,
    'ai': Icons.auto_awesome_rounded,
  };

  /// Resolves [name] (canonical or alias, case-insensitive) to its Material [IconData],
  /// falling back to [Icons.folder_outlined] when null, empty, or unrecognized.
  static IconData resolve(String? name) {
    final canonical = ProjectIcon.normalize(name);
    return icons[canonical] ?? Icons.folder_outlined;
  }
}
