import 'model_catalog.dart';
import 'model_modalities.dart';
import 'provider_adapter.dart';
import 'provider_config.dart';

/// Re-evaluate automatic image identities even when the model was saved by an
/// older version (or the user has automatic network discovery disabled).
/// Never change a manual profile, route override, token budget or selection.
ProviderConfig mergeDiscoveredModels(
  ProviderConfig provider,
  List<ModelInfo> discovered,
) {
  if (provider.apiType == ApiType.onDevice) return provider;
  final byId = {
    for (final info in discovered)
      if (info.id.trim().isNotEmpty) info.id: info,
  };
  final models = <ModelProfile>[];
  for (final saved in provider.models) {
    final info = byId.remove(saved.id);
    models.add(refreshDetectedProfile(saved, info?.modalities));
  }
  for (final info in byId.values) {
    final spec = ModelCatalog.detect(info.id, modalities: info.modalities);
    final api = provider.autoRouteModels
        ? modelApiType(
            info.id,
            fallback: provider.apiType,
            imageMode: spec?.imageGeneration,
          )
        : provider.apiType;
    final capable =
        spec?.capabilities ?? const ProviderCapabilities(contextWindow: 32768);
    final reasoning = capable.reasoning
        ? api == ApiType.messages &&
                  RegExp(
                    r'^claude-.*(?:5[.-]5|4[.-]6)(?:-|$)',
                  ).hasMatch(info.id.split('/').last)
              ? ReasoningMode.adaptive
              : ReasoningMode.enabled
        : ReasoningMode.off;
    models.add(
      ModelProfile(
        id: info.id,
        label: info.displayName == info.id ? null : info.displayName,
        autoDetect: true,
        capabilities: capable,
        maxOutputTokens: 8192,
        reasoningMode: reasoning,
        reasoningEffort: 'low',
      ),
    );
  }
  return provider.copyWith(models: models);
}

ModelProfile refreshDetectedProfile(
  ModelProfile saved,
  ModelModalities? evidence,
) {
  final old = saved.capabilities;
  final modalities = old.modalities.updatedBy(
    evidence ?? const ModelModalities(),
  );
  final spec = saved.autoDetect
      ? ModelCatalog.detect(saved.id, modalities: modalities)
      : null;
  if (spec == null ||
      (spec.imageGeneration == ImageGenerationMode.none &&
          modalities.isEmpty)) {
    return saved;
  }
  return ModelProfile(
    id: saved.id,
    label: saved.label,
    apiType: saved.apiType,
    autoDetect: true,
    reasoningMode: saved.reasoningMode,
    reasoningEffort: saved.reasoningEffort,
    thinkingBudgetTokens: saved.thinkingBudgetTokens,
    maxOutputTokens: saved.maxOutputTokens,
    capabilities: old.copyWith(
      modalities: modalities,
      imageGeneration: spec.imageGeneration,
      imageReferenceInput: spec.imageReferenceInput,
      vision:
          modalities.imageInput ??
          (spec.imageGeneration != ImageGenerationMode.none
              ? spec.vision
              : old.vision),
      tools: spec.imageGeneration != ImageGenerationMode.none
          ? false
          : old.tools,
      maxReferenceImages: spec.maxReferenceImages,
    ),
  );
}
