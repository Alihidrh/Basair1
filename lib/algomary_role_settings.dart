import 'package:flutter/material.dart';
import 'algomary_role_runtime.dart';

class AlgomaryRoleChoice {
  const AlgomaryRoleChoice(this.selection);
  final AlgomaryRoleSelection? selection;
}

/// One optional settings screen. It sends only the dedicated role credential
/// to the explicitly confirmed endpoint during the capability test, not library text.
class AlgomaryRoleSettingsDialog extends StatefulWidget{
  const AlgomaryRoleSettingsDialog({super.key,this.initialEndpoint='',this.previousPins=const {},this.active=false,this.discoverForTest});
  final String initialEndpoint;
  final Map<String,String> previousPins;
  final bool active;
  final Future<AlgomaryRoleCapabilities> Function(AlgomaryRoleConnection)? discoverForTest;
  @override State<AlgomaryRoleSettingsDialog> createState()=>_AlgomaryRoleSettingsDialogState();
}
class _AlgomaryRoleSettingsDialogState extends State<AlgomaryRoleSettingsDialog>{
  late final endpoint=TextEditingController(text:widget.initialEndpoint), token=TextEditingController();
  AlgomaryRoleConnection? tested;
  AlgomaryRoleCapabilities? capabilities;
  bool trusted=false,busy=false;
  String status='أدخل عنوان الخادم الداخلي ورمز أدوار بصائر الخاص؛ لا تُرسل المكتبة عند الفحص.';
  void changed(){if(!mounted)return;setState((){tested=null;capabilities=null;status='تغير الاتصال؛ أعد فحص القدرات.';});}
  Future<void> check()async{
    if(!trusted||busy)return;
    setState((){busy=true;tested=null;capabilities=null;status='فحص الاتصال المشفر، وبصمات الأدوار والتضمين…';});
    try{
      final c=AlgomaryRoleConnection(endpoint.text,token.text);final caps=await (widget.discoverForTest?.call(c)??c.discover());
      if(!mounted)return;
      setState((){tested=c;capabilities=caps;status=caps.ready?'تأكد عقد القدرات والبصمات على الخادم. لا اختبار جودة نموذج أو مكتبة بعد.':'بعض الأدوار غير متاحة؛ لا تشغيل دون تحقق الاستعداد.';});
    }on AlgomaryRoleFailure catch(e){if(mounted)setState(()=>status=e.toString());}
    catch(_){if(mounted)setState(()=>status='تعذر التحقق من اتصال الخادم؛ لم يعتمد أي دور.');}
    finally{if(mounted)setState(()=>busy=false);}
  }
  bool get changedPins {
    final current=capabilities?.pins;
    return current!=null&&widget.previousPins.isNotEmpty&&
      (current.length!=widget.previousPins.length||current.entries.any((e)=>widget.previousPins[e.key]!=e.value));
  }
  Widget role(String name,AlgomaryRoleInfo? info)=>ListTile(
    dense:true,contentPadding:EdgeInsets.zero,
    leading:Icon(info?.available==true?Icons.check_circle_outline:Icons.info_outline,size:19,
      color:info?.available==true?Colors.green.shade700:null),
    title:Text(name),subtitle:Text(info==null?'لم يُفحص':info.available?'متاح بعقد مثبت — ${info.model}':'غير متاح — ${info.reason??'غير محقق'}'),
  );
  @override Widget build(BuildContext context)=>Directionality(textDirection:TextDirection.rtl,child:AlertDialog(
    title:const Text('محرك بصائر — خادم الغماري الداخلي'),
    content:ConstrainedBox(constraints:const BoxConstraints(maxWidth:620),child:SingleChildScrollView(
      child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text(widget.active?'المحرك الداخلي محدد لهذه الجلسة.':'المحرك المحلي مستقل؛ لا يغير هذا الإعداد أوزانه أو فهرسه.'),
        const SizedBox(height:8),
        TextField(key:const Key('algomary-role-endpoint'),controller:endpoint,enabled:!busy,
          textDirection:TextDirection.ltr,keyboardType:TextInputType.url,onChanged:(_)=>changed(),
          decoration:const InputDecoration(labelText:'عنوان خادم الغماري الموثوق (HTTPS)',hintText:'https://server.example:18110')),
        TextField(key:const Key('algomary-role-token'),controller:token,enabled:!busy,obscureText:true,
          textDirection:TextDirection.ltr,autocorrect:false,enableSuggestions:false,onChanged:(_)=>changed(),
          decoration:const InputDecoration(labelText:'رمز أدوار بصائر (لا يُحفظ)',hintText:'basair-role-…')),
        CheckboxListTile(key:const Key('algomary-role-trust'),contentPadding:EdgeInsets.zero,
          value:trusted,onChanged:busy?null:(v){setState(()=>trusted=v??false);changed();},
          title:const Text('أؤكد أن هذا عنوان خادم الغماري الداخلي المقصود'),
          subtitle:const Text('HTTPS بشهادة موثوقة؛ HTTP على الجهاز نفسه فقط. يلزم تجهيز أدوار بصائر في الخادم (رمز مستقل، لا مفتاح المحادثة). الفحص يرسل الرمز لا نصوص المكتبة.')),
        Align(alignment:AlignmentDirectional.centerStart,child:OutlinedButton.icon(key:const Key('algomary-role-test'),
          onPressed:trusted&&!busy?check:null,icon:busy?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.verified_user_outlined),
          label:const Text('اختبار الاتصال والقدرات'))),
        Text(status,key:const Key('algomary-role-status')),
        if(capabilities!=null)...[
          const Divider(),
          role('Jais 3 7B — المخطط والقارئ والمحلل والمراجع والمركب',capabilities!.chat),
          role('Qwen3 Embedding 0.6B — التضمين المتوافق (1024 بُعدًا)',capabilities!.embedding),
          role('قياس الرموز الفعلي والسياق المتحقق 4096',capabilities!.chat),
          role('إعادة الترتيب',capabilities!.reranker),
          const Text('الحد الأعلى للجواب 1024 رمزًا لكل استدعاء؛ حرارة الخادم ثابتة 0.1 ضمن العقد 1. لا نماذج أو تنزيلات تلقائية؛ يظل التوثيق والتحقق محليين.'),
          if(capabilities!.ready)...[
            const SizedBox(height:8),
            const Text('بصمة أدوار اللغة'),SelectableText(capabilities!.chat.identity!,textDirection:TextDirection.ltr),
            const Text('بصمة التضمين'),SelectableText(capabilities!.embedding.identity!,textDirection:TextDirection.ltr),
          ],
          if(changedPins)const Text('تنبيه: تغيرت إحدى البصمات عن التحقق السابق. زر الاعتماد يثبت البصمات الجديدة صراحة ويمنع استكمال محادثة بهوية قديمة.',style:TextStyle(color:Colors.orange)),
        ],
        const SizedBox(height:8),
        const Text('يمكن العودة للمحرك المحلي باختيار صريح. لا تنتقل أي مهمة إليه تلقائيًا. عند الإرسال عبر الخادم سيطلب بصائر موافقة على نطاق المواد؛ الرمز مؤقت في ذاكرة التطبيق.'),
      ]),
    )),
    actions:[
      TextButton(key:const Key('algomary-role-local'),onPressed:busy?null:()=>Navigator.pop(context,const AlgomaryRoleChoice(null)),child:const Text('استخدم المحرك المحلي')),
      TextButton(onPressed:busy?null:()=>Navigator.pop(context),child:const Text('إلغاء')),
      FilledButton(key:const Key('algomary-role-apply'),onPressed:!busy&&trusted&&tested!=null&&capabilities?.ready==true?
        ()=>Navigator.pop(context,AlgomaryRoleChoice(AlgomaryRoleSelection(tested!,capabilities!))):null,
        child:const Text('اعتماد الأدوار لهذه الجلسة')),
    ],
  ));
  @override void dispose(){endpoint.dispose();token.dispose();super.dispose();}
}

