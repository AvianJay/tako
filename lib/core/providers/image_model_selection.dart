import 'model_identity.dart';
import 'provider_config.dart';

/// A local preference, not a benchmark. Compare product tiers across families,
/// and numeric generations only within a family. Keep configured order when
/// there is no evidence that one candidate is better than another.
ProviderConfig? preferredImageModel(Iterable<ProviderConfig> compatible) {
  ProviderConfig? best;
  ImageFamily? bestFamily;
  var bestTier = -1;
  var bestId = '';
  for (final candidate in compatible) {
    final id = catalogModelId(candidate.model);
    final family = imageFamily(id);
    final tier = _tier(id, family);
    if (tier > bestTier ||
        tier == bestTier &&
            family != null &&
            family == bestFamily &&
            _compareVersion(id, bestId) > 0) {
      best = candidate;
      bestFamily = family;
      bestTier = tier;
      bestId = id;
    }
  }
  return best;
}

final _budget = RegExp(
  r'(?:^|[-_.])(?:mini|nano|lite|flare|schnell|turbo|fast|flash|lightning)(?:[-_.]|$)',
);
final _flagship = RegExp(r'(?:^|[-_.])(?:ultra|max|sunburst)(?:[-_.]|$)');
final _premium = RegExp(r'(?:^|[-_.])(?:pro|quality)(?:[-_.]|$)');
int _tier(String id, ImageFamily? family) {
  if (family == ImageFamily.dallE) return 0; // legacy generation
  if (_budget.hasMatch(id.replaceFirst('nano-banana', 'banana'))) return 1;
  if (_flagship.hasMatch(id)) return 4;
  if (_premium.hasMatch(id)) return 3;
  if (family == ImageFamily.gptImage) return 3;
  return 2;
}

final _version = RegExp(r'\d+(?:\.\d+)*');
int _compareVersion(String a, String b) {
  List<int> parts(String id) =>
      _version
          .firstMatch(id)?[0]
          ?.split('.')
          .map((p) => int.tryParse(p) ?? 0)
          .toList() ??
      const [];
  final x = parts(a), y = parts(b);
  for (var i = 0; i < x.length || i < y.length; i++) {
    final cmp = (i < x.length ? x[i] : 0).compareTo(i < y.length ? y[i] : 0);
    if (cmp != 0) return cmp;
  }
  // Prefer the stable release to its preview at the same generation.
  return (b.contains('preview') ? 1 : 0) - (a.contains('preview') ? 1 : 0);
}
