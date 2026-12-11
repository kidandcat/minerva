/// Curated icon names for project cards (`ProjectsPanel` and `RemoteProjectsPage`).
///
/// Pure Dart so storage, workers and wire protocol can validate/normalize icon names without
/// depending on Flutter Material. See `ProjectIcons` in `app/lib/app/project_icons.dart` for
/// the Material `IconData` mapping.
abstract final class ProjectIcon {
  /// The default icon name when a project has no custom icon set.
  static const defaultName = 'folder';

  /// Canonical icon names supported on project cards.
  static const canonicalNames = <String>[
    'folder',
    'phone',
    'game',
    'code',
    'web',
    'receipt',
    'home',
    'health',
    'hardware',
    'school',
    'business',
    'rocket',
    'ai',
  ];

  /// Maps every accepted icon name and alias (lowercase) to its canonical name.
  static const aliases = <String, String>{
    'folder': 'folder',
    'phone': 'phone',
    'mobile': 'phone',
    'game': 'game',
    'code': 'code',
    'web': 'web',
    'receipt': 'receipt',
    'admin': 'receipt',
    'home': 'home',
    'family': 'home',
    'health': 'health',
    'hardware': 'hardware',
    'school': 'school',
    'kids': 'school',
    'business': 'business',
    'work': 'business',
    'rocket': 'rocket',
    'ai': 'ai',
    'auto_awesome': 'ai',
  };

  /// Compact catalog summary for tool descriptions and error messages.
  static const catalogDescription =
      'folder (default), phone/mobile, game, code, web, receipt/admin, home/family, '
      'health, hardware, school/kids, business/work, rocket, ai/auto_awesome';

  /// Normalizes [raw] to a canonical icon name, or returns null when empty or unrecognized.
  static String? normalize(String? raw) {
    final key = raw?.trim().toLowerCase();
    if (key == null || key.isEmpty) return null;
    return aliases[key];
  }
}
