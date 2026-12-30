import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/ai_model_catalog.dart';
import 'package:albaynat_true_rebuild/ai_model_identity.dart';
import 'package:albaynat_true_rebuild/ai_model_registry.dart';
import 'package:albaynat_true_rebuild/ai_operation_mode.dart';
import 'package:albaynat_true_rebuild/ai_verified_chat_activation.dart';

CatalogModel fixture({bool verified=true}) => CatalogModel(
  id:'catalog-chat',
  paths:['fixture-chat.gguf'],
  bytes:1234,
  expectedParts:1,
  metadata:{'general.name':'fixture chat','general.architecture':'qwen3','qwen3.context_length':8192},
  warnings:[],
  identity:verified?WeightIdentity([WeightPart(1234,'a'*64)],DateTime.utc(2026)):null,
);
void main(){
  test('explicit activation replaces stale single selection and binds actual weight identity',(){
    final model=fixture();
    final other=ModelEntry(id:'unrelated',name:'other',origin:ModelOrigin.ollamaModel,engine:engineOllama,providerRef:'other-model',enabled:false);
    final registry=ModelRegistry(entries:[other]);
    final result=prepareVerifiedChatActivation(ModelCatalog(models:[model]),registry,
      OperationSettings(mode:AiOperationMode.single,singleModelId:'old'),model);
    final selected=result.registry.byCatalogId(model.id)!;
    expect(selected.weightId,model.identity!.id);
    expect(selected.tasks,{ModelTask.chat});
    expect(selected.state,ModelState.registered);
    expect(selected.enabled,isTrue);
    expect(result.settings.singleModelId,selected.id);
    expect(result.registry.defaultFor(ModelTask.chat)?.id,selected.id);
    expect(result.registry.byId(other.id)?.toJson(),other.toJson());
  });
  test('repair reuses a stale catalog registry ID without retaining failed identity',(){
    final model=fixture();
    final stale=ModelEntry(id:'registered-old',name:'old chat',origin:ModelOrigin.localFile,
      catalogId:model.id,kind:ModelKind.llm,tasks:{ModelTask.chat},engine:engineLlamaCpp,
      weightId:WeightIdentity([WeightPart(1234,'b'*64)],DateTime.utc(2025)).id,
      state:ModelState.problem,stateNote:'أجزاء الملفات غير مكتملة في الكتالوج');
    final result=prepareVerifiedChatActivation(ModelCatalog(models:[model]),ModelRegistry(entries:[stale]),
      OperationSettings(mode:AiOperationMode.single,singleModelId:stale.id),model);
    expect(result.registry.byId(stale.id)!.weightId,model.identity!.id);
    expect(result.registry.byId(stale.id)!.state,ModelState.registered);
    expect(result.settings.singleModelId,stale.id);
    expect(result.registry.entries.length,1);
  });
  test('manual activation preserves all unrelated role choices',(){
    final model=fixture();
    final result=prepareVerifiedChatActivation(ModelCatalog(models:[model]),ModelRegistry(),
      OperationSettings(mode:AiOperationMode.manual,manual:{ModelTask.read:'reader',ModelTask.review:'reviewer'}),model);
    expect(result.settings.mode,AiOperationMode.manual);
    expect(result.settings.manual,{ModelTask.read:'reader',ModelTask.review:'reviewer',ModelTask.chat:result.registry.byCatalogId(model.id)!.id});
  });
  test('unverified or incomplete entries cannot activate',(){
    final model=fixture(verified:false);
    expect(()=>prepareVerifiedChatActivation(ModelCatalog(models:[model]),ModelRegistry(),OperationSettings(),model),throwsFormatException);
  });
}
