import 'package:flutter/material.dart';

const originalBlue=Color(0xFF103D5C);
const originalNavy=Color(0xFF0B2B41);
const originalGold=Color(0xFFFFC400);
const originalCard=Color(0xFFBAC5CB);

ThemeData originalTheme({String font='Adobe Arabic',bool night=false}) {
  final paper=night?const Color(0xFF2B3A46):originalCard;
  final writing=night?Colors.white:originalNavy;
  return ThemeData(useMaterial3:false,fontFamily:font,brightness:night?Brightness.dark:Brightness.light,
    scaffoldBackgroundColor:night?const Color(0xFF101C26):originalBlue,
    colorScheme:ColorScheme.fromSeed(seedColor:originalGold,brightness:night?Brightness.dark:Brightness.light).copyWith(
      primary:originalNavy,onPrimary:originalGold,secondary:originalGold,surface:paper,onSurface:writing),
    textTheme:(night?ThemeData.dark():ThemeData.light()).textTheme.apply(fontFamily:font,bodyColor:writing,displayColor:writing),
    appBarTheme:const AppBarTheme(backgroundColor:originalNavy,foregroundColor:originalGold,elevation:0),
    cardTheme:CardThemeData(color:paper,elevation:0,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(10))),
    dialogTheme:DialogThemeData(backgroundColor:paper),
    inputDecorationTheme:InputDecorationTheme(filled:true,fillColor:night?const Color(0xFF20303D):Colors.white,
      labelStyle:TextStyle(color:writing,fontSize:18),contentPadding:const EdgeInsets.symmetric(horizontal:12,vertical:10),
      border:OutlineInputBorder(borderRadius:BorderRadius.circular(10),borderSide:const BorderSide(color:originalGold))),
    filledButtonTheme:FilledButtonThemeData(style:FilledButton.styleFrom(backgroundColor:originalGold,foregroundColor:originalNavy)),
    outlinedButtonTheme:OutlinedButtonThemeData(style:OutlinedButton.styleFrom(foregroundColor:writing,side:const BorderSide(color:originalNavy))),
    textButtonTheme:TextButtonThemeData(style:TextButton.styleFrom(foregroundColor:writing)),
    tooltipTheme:const TooltipThemeData(waitDuration:Duration(milliseconds:500)),
    dividerColor:originalNavy.withValues(alpha:.2));
}
