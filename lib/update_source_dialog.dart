import 'package:flutter/material.dart';
import 'database.dart';
import 'updates.dart';

Future<void> editUpdateSource(BuildContext context,LibraryDatabase store) async {
  final current=await UpdateService(store).configuredSource();
  if(!context.mounted)return;
  await showDialog<void>(context:context,builder:(_)=>_SourceDialog(store:store,initial:current.toString()));
}
class _SourceDialog extends StatefulWidget {
  const _SourceDialog({required this.store,required this.initial});
  final LibraryDatabase store;
  final String initial;
  @override State<_SourceDialog> createState()=>_SourceDialogState();
}
class _SourceDialogState extends State<_SourceDialog> {
  late final input=TextEditingController(text:widget.initial);
  String? error;
  bool saving=false;
  @override void dispose(){input.dispose();super.dispose();}
  Future<void> save() async {
    setState(()=>saving=true);
    try {await UpdateService(widget.store).saveSource(input.text);if(mounted)Navigator.pop(context);}
    catch(e){if(mounted)setState((){saving=false;error='$e';});}
  }
  @override Widget build(BuildContext context)=>AlertDialog(
    title:const Text('رابط مصدر التحديث'),
    content:SizedBox(width:600,child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
      const Text('المصدر الافتراضي هو الرابط المستعاد من التطبيق الأصلي. لا يمكن للتطبيق تشغيل خادم متوقف؛ إذا تغيّر العنوان أدخل رابط مجلد HTTPS موثوق يوفر ملفات المحتوى الأصلية. لا تضع رابط صفحة الموقع أو ملف APK.'),
      const SizedBox(height:16),TextField(key:const Key('update-source-url'),controller:input,textDirection:TextDirection.ltr,
        decoration:InputDecoration(labelText:'رابط مجلد التحديث HTTPS',errorText:error,errorMaxLines:3),enabled:!saving),
      const SizedBox(height:8),const Text('تظل المكتبة والمحفوظات على جهازك. لا تُرسل بياناتك إلى هذا الرابط، ولا يُعطّل التحقق من شهادة الخادم.'),
    ])),actions:[
      TextButton(onPressed:saving?null:()=>setState((){input.text=UpdateService.baseUrl;error=null;}),child:const Text('الرابط الأصلي')),
      TextButton(onPressed:saving?null:()=>Navigator.pop(context),child:const Text('إلغاء')),
      FilledButton(onPressed:saving?null:save,child:const Text('حفظ المصدر')),
    ]);
}
