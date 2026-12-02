import '../util/json.dart';

/// The endpoint that actually advertised image output (if known).
enum ModelSurface { chat, images }

/// Persist only the capability evidence, never the raw model-list entry.
/// Null means unreported, not unsupported.
class ModelModalities {
  const ModelModalities({
    this.imageInput,
    this.imageOutput,
    this.textOutput,
    this.surface,
    this.referenceLimit,
  });
  final bool? imageInput, imageOutput, textOutput;
  final ModelSurface? surface;
  final int? referenceLimit;
  bool get isEmpty => imageInput == null && imageOutput == null;

  factory ModelModalities.fromModelList(
    JsonMap row, {
    bool imageCatalog = false,
  }) {
    Set<String>? parse(Object? value) {
      if (value is! List || value.isEmpty) return null;
      final types = <String>{};
      for (final item in value) {
        final type = asString(item) ?? asString(asMap(item)?['type']);
        if (type == null || type.trim().isEmpty) return null;
        types.add(type.trim().toLowerCase());
      }
      return types;
    }

    final arch = asMap(row['architecture']);
    final input =
        parse(arch?['input_modalities']) ?? parse(row['input_modalities']);
    final archOutput = parse(arch?['output_modalities']);
    final output = archOutput ?? parse(row['output_modalities']);
    final params = asMap(row['supported_parameters']);
    final limit = asInt(asMap(params?['input_references'])?['max']);
    return ModelModalities(
      imageInput: input?.contains('image'),
      imageOutput: imageCatalog ? true : output?.contains('image'),
      textOutput: imageCatalog ? false : output?.contains('text'),
      referenceLimit: limit != null && limit >= 0 ? limit : null,
      surface: imageCatalog
          ? ModelSurface.images
          : archOutput != null
          ? ModelSurface.chat
          : null,
    );
  }

  ModelModalities updatedBy(ModelModalities newer) => newer.isEmpty
      ? this
      : ModelModalities(
          imageInput: newer.imageInput ?? imageInput,
          imageOutput: newer.imageOutput ?? imageOutput,
          textOutput: newer.textOutput ?? textOutput,
          surface: newer.imageOutput == null ? surface : newer.surface,
          referenceLimit: newer.referenceLimit ?? referenceLimit,
        );
  factory ModelModalities.fromJson(JsonMap json) => ModelModalities(
    imageInput: asBool(json['imageInput']),
    imageOutput: asBool(json['imageOutput']),
    textOutput: asBool(json['textOutput']),
    referenceLimit: asInt(json['referenceLimit']),
    surface: ModelSurface.values
        .where((s) => s.name == json['surface'])
        .firstOrNull,
  );
  JsonMap toJson() => {
    if (imageInput != null) 'imageInput': imageInput,
    if (imageOutput != null) 'imageOutput': imageOutput,
    if (textOutput != null) 'textOutput': textOutput,
    if (referenceLimit != null) 'referenceLimit': referenceLimit,
    if (surface != null) 'surface': surface!.name,
  };
}
