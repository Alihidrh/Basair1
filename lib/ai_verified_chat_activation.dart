import 'ai_model_catalog.dart';
import 'ai_model_registry.dart';
import 'ai_operation_mode.dart';

/// Only called after the owner's explicit activate action AND full weight verification.
/// This updates the selected model, not the embedding index or other assignments.
({ModelRegistry registry, OperationSettings settings}) prepareVerifiedChatActivation(
  ModelCatalog catalog, ModelRegistry registry, OperationSettings settings, CatalogModel model,
) {
  final saved = catalog.models.where((m) => m.id == model.id).firstOrNull;
  if (saved == null || !saved.complete || saved.identity == null ||
      model.identity == null || !model.complete ||
      model.identity!.id != saved.identity!.id ||
      model.locationKey != saved.locationKey) {
    throw const FormatException('يلزم تسجيل النموذج المكتمل وبصمته المتحققة قبل التفعيل');
  }
  final previous = registry.byCatalogId(saved.id);
  final matchingPrevious = previous != null && previous.weightId == saved.identity!.id ? previous : null;
  var next = registry.syncCatalog(catalog, onlyCatalogId: saved.id).registry;
  final e = next.byCatalogId(saved.id)!;
  if (e.origin != ModelOrigin.localFile || e.engine != engineLlamaCpp) {
    throw const FormatException('هذا السجل ليس نموذج ملفات محليًا');
  }
  if (previous != null && previous.kind != ModelKind.unknown &&
      previous.kind != ModelKind.llm) {
    throw const FormatException('النموذج مخصص لوظيفة مختلفة؛ لا يتغير فهرس التضمين أو إعادة الترتيب');
  }
  final tasks = <ModelTask>{
    if (matchingPrevious != null && matchingPrevious.kind == ModelKind.llm)
      ...matchingPrevious.tasks.where(languageTasks.contains),
    ModelTask.chat,
  };
  next = next.replace(e.copyWith(
    kind: ModelKind.llm,
    tasks: tasks,
    clearIndexId: true,
    state: ModelState.registered, // verification is not proof of model execution
    stateNote: '',
    enabled: true,
    tests: matchingPrevious?.tests ?? const [],
  ));
  next = next.setDefault(e.id, ModelTask.chat);
  final nextSettings = switch (settings.mode) {
    AiOperationMode.single => settings.copyWith(singleModelId: e.id),
    AiOperationMode.manual => settings.copyWith(manual: {...settings.manual, ModelTask.chat: e.id}),
    AiOperationMode.auto => settings,
  };
  return (registry: next, settings: nextSettings);
}
