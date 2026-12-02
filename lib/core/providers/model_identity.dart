/// Normalize for lookup only. Keep the exact, qualified ID on the wire.
String catalogModelId(String model) => model
    .trim()
    .toLowerCase()
    .split('/')
    .last
    .replaceFirst(
      RegExp(r'(?::(?:free|nitro|online|floor|exacto|thinking))+$'),
      '',
    )
    .replaceFirst(RegExp(r'-(?:20\d{2}-\d{2}-\d{2}|20\d{6})$'), '');

enum ImageFamily {
  gptImage,
  geminiImage,
  grokImage,
  dallE,
  imagen,
  flux,
  seedream,
  qwenImage,
  diffusion,
  ideogram,
  cogview,
  zImage,
  glmImage,
  recraft,
  riverflow,
}

/// Match generator families, not words like "vision" or "image" in arbitrary
/// model names. A vision encoder, captioner or video model is not a generator.
ImageFamily? imageFamily(String id) {
  if (_nonGenerator.hasMatch(id)) return null;
  if (id.startsWith('gemini-') && id.split('-').contains('image')) {
    return ImageFamily.geminiImage;
  }
  for (final (pattern, family) in _families) {
    if (pattern.hasMatch(id)) return family;
  }
  return null;
}

final _nonGenerator = RegExp(
  r'(?:^|[-_.])(?:embeddings?|embed|encoder|caption(?:er|ing)?|understanding|video|i2v)(?:[-_.]|$)',
);
final _families = [
  (RegExp(r'^(?:chat)?gpt-image(?:-|$)'), ImageFamily.gptImage),
  (RegExp(r'^(?:gemini-)?nano-banana(?:-|$)'), ImageFamily.geminiImage),
  (
    RegExp(r'^grok-(?:imagine|\d+(?:\.\d+)?)-image(?:-|$)'),
    ImageFamily.grokImage,
  ),
  (RegExp(r'^dall-e-\d'), ImageFamily.dallE),
  (RegExp(r'^imagen-\d'), ImageFamily.imagen),
  (RegExp(r'^flux(?:[.\d-]|$)'), ImageFamily.flux),
  (RegExp(r'^(?:doubao-)?seedream(?:-|$)'), ImageFamily.seedream),
  (RegExp(r'^qwen-image(?:-|$)'), ImageFamily.qwenImage),
  (RegExp(r'^(?:stable-diffusion|stable-image)(?:-|$)'), ImageFamily.diffusion),
  (RegExp(r'^ideogram-v?\d'), ImageFamily.ideogram),
  (RegExp(r'^cogview-?\d'), ImageFamily.cogview),
  (RegExp(r'^glm-image(?:-|$)'), ImageFamily.glmImage),
  (RegExp(r'^z-image(?:-|$)'), ImageFamily.zImage),
  (RegExp(r'^recraft-v?\d'), ImageFamily.recraft),
  (RegExp(r'^riverflow-v?\d'), ImageFamily.riverflow),
];
