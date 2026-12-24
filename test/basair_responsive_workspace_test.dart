import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:albaynat_true_rebuild/original_theme.dart';

void main(){
  testWidgets('compact Arabic navigation remains accessible and ordered RTL',(tester)async{
    tester.view.physicalSize=const Size(360,640);
    tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    int selected=0;
    await tester.pumpWidget(MaterialApp(theme:originalTheme(),
      builder:(context,child)=>MediaQuery(data:MediaQuery.of(context).copyWith(textScaler:TextScaler.linear(1.6)),
        child:Directionality(textDirection:TextDirection.rtl,child:child!)),
      home:Scaffold(bottomNavigationBar:BasairNavigation(index:0,onSelected:(v)=>selected=v))));
    final nav=tester.widget<NavigationBar>(find.byKey(const Key('basair-bottom-navigation')));
    expect(nav.labelBehavior,NavigationDestinationLabelBehavior.onlyShowSelected);
    expect(nav.destinations.length,5);
    expect(tester.getCenter(find.byIcon(Icons.home_rounded)).dx,
      greaterThan(tester.getCenter(find.byIcon(Icons.tune_outlined)).dx));
    await tester.tap(find.byIcon(Icons.auto_awesome_outlined));
    expect(selected,2);
    expect(tester.takeException(),isNull);
  });
  testWidgets('desktop navigation preserves all labels',(tester)async{
    tester.view.physicalSize=const Size(1280,800);
    tester.view.devicePixelRatio=1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(theme:originalTheme(),home:Scaffold(
      bottomNavigationBar:BasairNavigation(index:2,onSelected:(_){}))));
    final nav=tester.widget<NavigationBar>(find.byKey(const Key('basair-bottom-navigation')));
    expect(nav.labelBehavior,NavigationDestinationLabelBehavior.alwaysShow);
    expect(nav.height,56);
    expect(tester.takeException(),isNull);
  });
  testWidgets('short window preserves actual conversation area and scrollable controls',(tester)async{
    await tester.pumpWidget(MaterialApp(theme:originalTheme(),home:Scaffold(body:
      Center(child:SizedBox(width:360,height:320,child:BasairWorkspace(
        controls:Column(children:List.generate(12,(i)=>Text('خيار $i'))),
        conversation:const ColoredBox(key:Key('conversation-area'),color:Colors.blue),
        composer:Column(children:List.generate(14,(i)=>Text('مرفق $i'))),
        footer:const Text('راجع المصادر قبل اعتماد الإجابة'),
      ))))));
    expect(tester.getSize(find.byKey(const Key('conversation-area'))).height,greaterThan(0));
    expect(find.byKey(const Key('basair-workspace-controls')),findsOneWidget);
    expect(find.byKey(const Key('basair-workspace-composer')),findsOneWidget);
    await tester.drag(find.byKey(const Key('basair-workspace-composer')),const Offset(0,-160));
    await tester.pumpAndSettle();
    expect(tester.takeException(),isNull);
  });
}
