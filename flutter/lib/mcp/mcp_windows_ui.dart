import 'dart:convert';

import 'mcp_dispatcher.dart';

// Window tools read and drive windows on a Windows peer with UI Automation.
// They run _kScript through `run_command`, so they need nothing new on the
// peer. Windows hides the contents of windows that run as administrator from
// this script, and the secure desktop (UAC, sign-in) is out of its reach.

const String _kResultPrefix = 'RDUIA:';
const String _kResultSuffix = ':RDUIA';

// `{ARGS}` is the arguments as base64 UTF-8 JSON. The script prints a JSON
// object, with `error` when it failed, between _kResultPrefix and
// _kResultSuffix. It is base64 in lines shorter than the terminal: a longer
// line can come back with a character repeated where it wraps. Rectangles
// are [x, y, width, height] in physical pixels of the virtual screen.
const String _kScript = r'''
$ErrorActionPreference='Stop'
$a=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{ARGS}'))|ConvertFrom-Json
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$AE=[Windows.Automation.AutomationElement]
# PowerShell does not load the providers for classic (Win32) controls on its own,
# and registering them fails until RootElement has been used once.
try{[void]$AE::RootElement;Add-Type -AssemblyName UIAutomationClientsideProviders
  [Windows.Automation.ClientSettings]::RegisterClientSideProviderAssembly([UIAutomationClientsideProviders.UIAutomationClientSideProviders].Assembly.GetName())}catch{}
function Done($o){
  $j=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($o|ConvertTo-Json -Depth 5 -Compress)))
  'RDUIA:';for($i=0;$i -lt $j.Length;$i+=200){$j.Substring($i,[Math]::Min(200,$j.Length-$i))};':RDUIA'
}
function Rect($r){if($r.IsEmpty -or $r.Width -le 0 -or $r.Height -le 0){$null}else{@([int]$r.X,[int]$r.Y,[int]$r.Width,[int]$r.Height)}}
function Cut($s,$n){if($null -eq $s){$null}elseif($s.Length -gt $n){$s.Substring(0,$n)+'...'}else{$s}}
function Win($h){
  try{$w=$AE::FromHandle([IntPtr][long]$h)}catch{throw "No window with handle $h. Call list_windows again."}
  $w
}
function Top($e){
  $t=[Windows.Automation.TreeWalker]::ControlViewWalker;$r=$AE::RootElement;$p=$e
  while($e -and -not $e.Equals($r)){$p=$e;$e=$t.GetParent($e)}
  $p
}
$fg=0;try{$fg=(Top $AE::FocusedElement).Current.NativeWindowHandle}catch{}
try{switch($a.op){
'list'{
  $names=@{}
  $out=foreach($w in $AE::RootElement.FindAll('Children',[Windows.Automation.Condition]::TrueCondition)){
    $c=$w.Current
    if(-not $c.Name){continue}
    $id=$c.ProcessId
    if(-not $names.ContainsKey($id)){$names[$id]=try{(Get-Process -Id $id).ProcessName}catch{''}}
    $st=$null;$o=$null
    if($w.TryGetCurrentPattern([Windows.Automation.WindowPattern]::Pattern,[ref]$o)){$st="$($o.Current.WindowVisualState)".ToLower()}
    [ordered]@{window=$c.NativeWindowHandle;title=(Cut $c.Name 200);process=$names[$id];pid=$id;class=$c.ClassName;rect=(Rect $c.BoundingRectangle);state=$st;focused=($c.NativeWindowHandle -eq $fg)}
  }
  Done @{windows=@($out)}
}
'read'{
  $w=Win $a.window
  $cr=New-Object Windows.Automation.CacheRequest
  foreach($p in 'Name','ControlType','BoundingRectangle','IsEnabled','IsOffscreen','HasKeyboardFocus','RuntimeId','IsInvokePatternAvailable','IsTogglePatternAvailable','IsSelectionItemPatternAvailable','IsExpandCollapsePatternAvailable','IsValuePatternAvailable'){$cr.Add($AE::($p+'Property'))}
  $cr.Add([Windows.Automation.ValuePattern]::ValueProperty);$cr.Add([Windows.Automation.ValuePattern]::IsReadOnlyProperty)
  $cr.Add([Windows.Automation.TogglePattern]::ToggleStateProperty)
  $cr.Add([Windows.Automation.SelectionItemPattern]::IsSelectedProperty)
  $cr.Add([Windows.Automation.ExpandCollapsePattern]::ExpandCollapseStateProperty)
  $cr.TreeScope='Element,Descendants';$cr.TreeFilter=[Windows.Automation.Automation]::ControlViewCondition
  $h=$cr.Activate();try{$root=$w.GetUpdatedCache($cr)}finally{$h.Dispose()}
  $max=[int]$a.max;$q=$a.name;$ty=$a.type;$list=New-Object Collections.ArrayList;$seen=0;$more=$false
  $stack=New-Object Collections.Stack;$stack.Push(@($root,0))
  while($stack.Count){
    $e,$d=$stack.Pop();$seen++
    $kids=$e.CachedChildren;for($i=$kids.Count-1;$i -ge 0;$i--){$stack.Push(@($kids[$i],($d+1)))}
    $n=$e.Cached.Name;$ct=$e.Cached.ControlType;$t=if($ct){$ct.ProgrammaticName.Substring(12)}else{'Unknown'}
    $act=@();$v=$null
    if($e.GetCachedPropertyValue($AE::IsInvokePatternAvailableProperty)){$act+='invoke'}
    if($e.GetCachedPropertyValue($AE::IsTogglePatternAvailableProperty)){$act+='toggle'}
    if($e.GetCachedPropertyValue($AE::IsSelectionItemPatternAvailableProperty)){$act+='select'}
    if($e.GetCachedPropertyValue($AE::IsExpandCollapsePatternAvailableProperty)){$act+='expand','collapse'}
    if($e.GetCachedPropertyValue($AE::IsValuePatternAvailableProperty)){
      $v=Cut "$($e.GetCachedPropertyValue([Windows.Automation.ValuePattern]::ValueProperty))" 200
      if(-not $e.GetCachedPropertyValue([Windows.Automation.ValuePattern]::IsReadOnlyProperty)){$act+='set_value'}
    }
    if($d -eq 0){continue}
    if(-not $n -and -not $v -and -not $act){continue}
    if($e.Cached.IsOffscreen -and -not $a.offscreen){continue}
    if($q -and "$n $v" -notlike "*$q*"){continue}
    if($ty -and $t -ne $ty){continue}
    if($list.Count -ge $max){$more=$true;break}
    $o=[ordered]@{id=($e.GetCachedPropertyValue($AE::RuntimeIdProperty) -join '.');type=$t;name=(Cut $n 150);depth=$d}
    if($v){$o.value=$v}
    $r=Rect $e.Cached.BoundingRectangle;if($r){$o.rect=$r}
    if($act){$o.actions=$act}
    if(-not $e.Cached.IsEnabled){$o.disabled=$true}
    if($e.Cached.HasKeyboardFocus){$o.focused=$true}
    if($act -contains 'toggle'){$o.toggle="$($e.GetCachedPropertyValue([Windows.Automation.TogglePattern]::ToggleStateProperty))".ToLower()}
    if($act -contains 'select' -and $e.GetCachedPropertyValue([Windows.Automation.SelectionItemPattern]::IsSelectedProperty)){$o.selected=$true}
    if($act -contains 'expand'){$o.expanded="$($e.GetCachedPropertyValue([Windows.Automation.ExpandCollapsePattern]::ExpandCollapseStateProperty))".ToLower()}
    [void]$list.Add($o)
  }
  $c=$w.Current
  Done ([ordered]@{window=$c.NativeWindowHandle;title=$c.Name;rect=(Rect $c.BoundingRectangle);focused=($c.NativeWindowHandle -eq $fg);scanned=$seen;elements=@($list);more=$more})
}
'act'{
  $w=Win $a.window;$e=$w
  if($a.element){
    $rid=[int[]]($a.element -split '\.')
    $e=$w.FindFirst('Subtree',(New-Object Windows.Automation.PropertyCondition($AE::RuntimeIdProperty,$rid)))
    if(-not $e){throw "No element $($a.element) in this window. Call read_window again."}
  }
  $x=$a.action
  if($x -eq 'focus' -and -not $a.element){
    # A top-level window often refuses UI Automation focus; activate it instead.
    $o=$null
    if($w.TryGetCurrentPattern([Windows.Automation.WindowPattern]::Pattern,[ref]$o) -and $o.Current.WindowVisualState -eq 'Minimized'){$o.SetWindowVisualState('Normal')}
    if(-not (New-Object -ComObject WScript.Shell).AppActivate($w.Current.Name)){throw 'Windows did not bring the window to the front.'}
    Done ([ordered]@{ok=$true;finished=$true;rect=(Rect $w.Current.BoundingRectangle)})
    return
  }
  $pat=@{invoke='InvokePattern';toggle='TogglePattern';select='SelectionItemPattern';expand='ExpandCollapsePattern';collapse='ExpandCollapsePattern';set_value='ValuePattern';close='WindowPattern';minimize='WindowPattern';maximize='WindowPattern';restore='WindowPattern'}[$x]
  $o=$null
  if($pat -and -not $e.TryGetCurrentPattern(("Windows.Automation.$pat" -as [type])::Pattern,[ref]$o)){throw "The element does not support $x."}
  # Invoking can wait for a dialog it opens, so act on another thread and stop waiting after a while.
  $ps=[PowerShell]::Create()
  [void]$ps.AddScript({param($e,$o,$x,$val)
    switch($x){
      'invoke'{$o.Invoke()} 'toggle'{$o.Toggle()} 'select'{$o.Select()}
      'expand'{$o.Expand()} 'collapse'{$o.Collapse()} 'set_value'{$o.SetValue($val)}
      'focus'{$e.SetFocus()} 'close'{$o.Close()}
      'minimize'{$o.SetWindowVisualState('Minimized')} 'maximize'{$o.SetWindowVisualState('Maximized')} 'restore'{$o.SetWindowVisualState('Normal')}
    }}).AddArgument($e).AddArgument($o).AddArgument($x).AddArgument("$($a.value)")
  $h=$ps.BeginInvoke();$fin=$h.AsyncWaitHandle.WaitOne(5000)
  if($fin){try{$ps.EndInvoke($h)|Out-Null}catch{throw $_.Exception.InnerException};if($ps.HadErrors){throw $ps.Streams.Error[0]}}
  $r=[ordered]@{ok=$true;finished=$fin}
  if($x -ne 'close'){try{$r.rect=Rect $e.Current.BoundingRectangle}catch{}}
  Done $r
}
}}
catch{Done @{error="$($_.Exception.Message)"}}
''';

/// The command that runs [args] (`op` is `list`, `read` or `act`). Its first
/// line is [summary], so the approval dialog starts with what it is for.
String mcpWindowsUiCommand(String summary, Map<String, dynamic> args) {
  final encoded = base64Encode(utf8.encode(jsonEncode(args)));
  return '# $summary\n${_kScript.trim().replaceFirst('{ARGS}', encoded)}';
}

/// Reads the result of [mcpWindowsUiCommand] from a run_command [snapshot] and
/// moves every `rect` onto the display that holds its centre, as [displays]
/// from get_session give them, so they match screenshot and mouse pixels.
Map<String, dynamic> mcpWindowsUiResult(
    Map<String, dynamic> snapshot, List<dynamic> displays) {
  final state = snapshot['state'];
  if (state != 'done') {
    final message = snapshot['message'];
    if (state == 'failed' || state == 'stopped') {
      throw McpToolException(
          message is String ? message : 'The command $state.');
    }
    throw McpToolException('The command is still $state, so the result is not '
        'available yet. Try again once the user has approved it, or turn on '
        'automatic approval of commands.');
  }
  final output = '${snapshot['output'] ?? ''}';
  final start = output.lastIndexOf(_kResultPrefix);
  final end = start < 0 ? -1 : output.indexOf(_kResultSuffix, start);
  if (end < 0) {
    final tail =
        output.length > 600 ? output.substring(output.length - 600) : output;
    throw McpToolException('The window script did not return a result. '
        'Output: ${tail.trim()}');
  }
  final encoded = output
      .substring(start + _kResultPrefix.length, end)
      .replaceAll(RegExp(r'\s'), '');
  final Map<String, dynamic> result;
  try {
    result = jsonDecode(utf8.decode(base64Decode(encoded)))
        as Map<String, dynamic>;
  } on FormatException {
    throw McpToolException('The window script returned an invalid result.');
  }
  final error = result['error'];
  if (error != null) throw McpToolException('$error');
  return _mapRects(result, displays) as Map<String, dynamic>;
}

Object? _mapRects(Object? value, List<dynamic> displays) {
  if (value is List) return [for (final v in value) _mapRects(v, displays)];
  if (value is! Map<String, dynamic>) return value;
  final out = <String, dynamic>{};
  value.forEach((key, v) {
    if (key == 'rect' && v is List && v.length == 4) {
      out.addAll(mcpDisplayRect(v.cast<num>(), displays));
    } else {
      out[key] = _mapRects(v, displays);
    }
  });
  return out;
}

/// [rect] relative to the display that holds its centre, with that display's
/// index when it is not the first one. Without a matching display it stays in
/// screen pixels.
Map<String, dynamic> mcpDisplayRect(List<num> rect, List<dynamic> displays) {
  final cx = rect[0] + rect[2] / 2, cy = rect[1] + rect[3] / 2;
  for (final d in displays) {
    if (d is! Map) continue;
    final x = d['x'], y = d['y'], w = d['width'], h = d['height'];
    if (x is! num || y is! num || w is! num || h is! num) continue;
    if (cx >= x && cx < x + w && cy >= y && cy < y + h) {
      return {
        if ((d['index'] ?? 0) != 0) 'display': d['index'],
        'rect': [rect[0] - x, rect[1] - y, rect[2], rect[3]],
      };
    }
  }
  return {'rect': rect};
}
