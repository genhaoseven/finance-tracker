import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_selector/file_selector.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:excel/excel.dart' as excel_lib;
import 'package:http/http.dart' as http;
import 'package:fast_gbk/fast_gbk.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'dart:convert';
import 'dart:math' as math;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  
  if (Platform.isWindows || Platform.isLinux) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  
  await AppState.loadAllData();
  runApp(const FinanceTrackerApp());
}

class FinanceTrackerApp extends StatelessWidget {
  const FinanceTrackerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: AppState.themeNotifier,
      builder: (_, ThemeMode currentMode, __) {
        return MaterialApp(
          title: '极简记账 Pro',
          debugShowCheckedModeBanner: false,
          themeMode: currentMode,
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF4F46E5), brightness: Brightness.light),
            scaffoldBackgroundColor: const Color(0xFFF2F2F7),
            fontFamily: 'Roboto',
          ),
          darkTheme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF4F46E5), brightness: Brightness.dark),
            scaffoldBackgroundColor: const Color(0xFF121212), 
            fontFamily: 'Roboto',
          ),
          home: const MainScreen(),
        );
      },
    );
  }
}

// ----------------------------------------------------
// 🌟 商业化核心引擎 (SQLite 持久化 + 规则引擎 + 外观管理)
// ----------------------------------------------------
class AppState {
  static List<Map<String, dynamic>> allTransactions = [];
  static bool isLoading = false;
  static VoidCallback? onDataChanged;
  static String currentFilter = '本月';

  static String userApiKey = ''; 
  static Map<String, String> localRules = {}; 
  static ValueNotifier<ThemeMode> themeNotifier = ValueNotifier(ThemeMode.system);
  
  static late Database database;

  static Future<void> loadAllData() async {
    final prefs = await SharedPreferences.getInstance();
    
    userApiKey = prefs.getString('api_key') ?? '';
    
    String? themeStr = prefs.getString('app_theme');
    if (themeStr == 'light') themeNotifier.value = ThemeMode.light;
    else if (themeStr == 'dark') themeNotifier.value = ThemeMode.dark;
    else themeNotifier.value = ThemeMode.system;

    final dir = await getApplicationSupportDirectory();
    final dbPath = p.join(dir.path, 'finance_tracker.db');
    database = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE transactions (
            id TEXT PRIMARY KEY,
            time TEXT,
            amount REAL,
            counterparty TEXT,
            description TEXT,
            category TEXT
          )
        ''');
      }
    );

    String? oldTxnsJson = prefs.getString('transactions_db');
    if (oldTxnsJson != null && oldTxnsJson.isNotEmpty) {
      List<dynamic> parsed = jsonDecode(oldTxnsJson);
      var batch = database.batch();
      for (var item in parsed) {
        batch.insert('transactions', Map<String, dynamic>.from(item as Map), conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
      await prefs.remove('transactions_db'); 
      debugPrint("✅ 旧版 SharedPreferences 数据已成功迁移至 SQLite！");
    }

    final List<Map<String, dynamic>> maps = await database.query('transactions', orderBy: 'time DESC');
    allTransactions = List<Map<String, dynamic>>.from(maps);

    String? rulesJson = prefs.getString('local_rules');
    if (rulesJson != null && rulesJson.isNotEmpty) {
      try {
        Map<String, dynamic> decoded = jsonDecode(rulesJson);
        localRules = decoded.map((key, value) => MapEntry(key, value.toString()));
      } catch (e) {
        debugPrint("解析本地规则失败: $e");
      }
    } else {
      localRules = {
        '麦当劳': '饮食', '肯德基': '饮食', '星巴克': '饮食', '瑞幸': '饮食',
        '滴滴': '交通', '地铁': '交通', '公交': '交通', '12306': '交通',
        '美团': '饮食', '饿了么': '饮食', '淘宝': '购物', '京东': '购物',
      };
      await saveLocalRules();
    }
  }

  static Future<void> saveThemeMode(ThemeMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    String themeStr = 'system';
    if (mode == ThemeMode.light) themeStr = 'light';
    if (mode == ThemeMode.dark) themeStr = 'dark';
    await prefs.setString('app_theme', themeStr);
    themeNotifier.value = mode;
  }

  static Future<void> saveSettings(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('api_key', key);
    userApiKey = key;
  }

  static Future<void> saveLocalRules() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('local_rules', jsonEncode(localRules));
  }

  // 🌟 终极防弹解析器：彻底解决支付宝 CSV 格式怪异问题
  static Future<List<Map<String, dynamic>>> parseFileLocally(XFile file) async {
    final fileBytes = await file.readAsBytes();
    final fileName = file.name.toLowerCase();
    List<List<dynamic>> rows = [];

    if (fileName.endsWith('.csv')) {
      String csvString = '';
      try {
        csvString = utf8.decode(fileBytes);
      } catch (e) {
        try {
          csvString = gbk.decode(fileBytes);
        } catch (e2) {
          throw Exception("无法识别的 CSV 编码格式，请确保是支付宝或微信直接导出的文件。");
        }
      }

      // 处理支付宝的恶心隐藏字符，彻底清理换行
      final lines = csvString.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
      for (var line in lines) {
        if (line.trim().isEmpty) continue;
        var row = <dynamic>[];
        bool inQuotes = false;
        StringBuffer currentField = StringBuffer();
        for (int i = 0; i < line.length; i++) {
          if (line[i] == '"') {
            inQuotes = !inQuotes;
          } else if (line[i] == ',' && !inQuotes) {
            // 彻底去除支付宝喜欢加的制表符 \t
            row.add(currentField.toString().replaceAll('\t', '').trim());
            currentField.clear();
          } else {
            currentField.write(line[i]);
          }
        }
        row.add(currentField.toString().replaceAll('\t', '').trim());
        rows.add(row);
      }
    } else if (fileName.endsWith('.xlsx') || fileName.endsWith('.xls')) {
      var excel = excel_lib.Excel.decodeBytes(fileBytes);
      var table = excel.tables[excel.tables.keys.first];
      if (table != null) {
        for (var row in table.rows) {
          rows.add(row.map((e) => e?.value?.toString().trim() ?? '').toList());
        }
      }
    } else {
      throw Exception('不支持的文件格式，仅支持 .csv 或 .xlsx');
    }

    List<Map<String, dynamic>> parsedTxns = [];
    int headerIdx = -1;
    
    // 🌟 寻找表头算法：模糊匹配，无视全半角符号
    for (int i = 0; i < rows.length; i++) {
      if (rows[i].length < 5) continue; 
      
      String rowContent = rows[i].join('').replaceAll(' ', '').replaceAll('（', '(').replaceAll('）', ')');
      if (rowContent.contains('交易单号') || 
          rowContent.contains('交易订单号') || 
          rowContent.contains('交易号') || 
          rowContent.contains('交易时间') || 
          rowContent.contains('付款时间')) {
        headerIdx = i;
        break;
      }
    }

    if (headerIdx == -1) {
      throw Exception('未找到有效的账单表头，请确认是否为微信或支付宝官方导出的账单格式。');
    }

    // 记录每列的真正用途（智能索引）
    final headers = rows[headerIdx].map((e) => e.toString().replaceAll(' ', '').replaceAll('（', '(').replaceAll('）', ')')).toList();
    
    // 寻找关键列的索引
    int timeIdx = -1, typeIdx = -1, statusIdx = -1, amountIdx = -1, idIdx = -1, counterpartyIdx = -1, descIdx = -1;
    
    for (int i = 0; i < headers.length; i++) {
      String h = headers[i];
      if (h.contains('时间')) timeIdx = i;
      if (h.contains('收/支') || h.contains('收支')) typeIdx = i;
      if (h.contains('状态')) statusIdx = i;
      if (h.contains('金额')) amountIdx = i;
      if (h.contains('交易单号') || h.contains('订单号') || h == '交易号') idIdx = i;
      if (h.contains('交易对方')) counterpartyIdx = i;
      if (h.contains('商品')) descIdx = i;
    }

    for (int i = headerIdx + 1; i < rows.length; i++) {
      var row = rows[i];
      if (row.isEmpty || row.length < headers.length) continue;
      
      String type = typeIdx != -1 ? row[typeIdx].toString() : '';
      String status = statusIdx != -1 ? row[statusIdx].toString() : '';
      
      // 严格过滤支出
      if (type != '支出') continue;
      if (status.isNotEmpty && !status.contains('成功')) continue;

      String amountRaw = amountIdx != -1 ? row[amountIdx].toString() : '0';
      double amount = double.tryParse(amountRaw.replaceAll(RegExp(r'[^\d.]'), '')) ?? 0.0;
      if (amount <= 0) continue;

      String timeStr = timeIdx != -1 ? row[timeIdx].toString() : '';
      String txnId = idIdx != -1 ? row[idIdx].toString() : '';
      String counterparty = counterpartyIdx != -1 ? row[counterpartyIdx].toString() : '';
      String desc = descIdx != -1 ? row[descIdx].toString() : '';

      if (counterparty.isEmpty && desc.isEmpty) continue;

      parsedTxns.add({
        'id': txnId.isEmpty ? math.Random().nextInt(999999).toString() : txnId,
        'time': timeStr,
        'amount': amount,
        'counterparty': counterparty,
        'description': desc,
        'category': '待分类', 
      });
    }

    return parsedTxns;
  }

  static Future<List<Map<String, dynamic>>> categorizeViaProxy(List<Map<String, dynamic>> txns, Function(String) onProgress) async {
    List<Map<String, dynamic>> aiPendingTxns = [];
    int ruleMatchedCount = 0;

    for (var txn in txns) {
      String merchant = txn['counterparty'].toString();
      String matchedCategory = '';
      
      for (var ruleKey in localRules.keys) {
        if (merchant.contains(ruleKey)) {
          matchedCategory = localRules[ruleKey]!;
          break;
        }
      }

      if (matchedCategory.isNotEmpty) {
        txn['category'] = matchedCategory;
        ruleMatchedCount++;
      } else {
        aiPendingTxns.add(txn);
      }
    }

    onProgress("本地规则引擎命中 $ruleMatchedCount 笔记录，省下了一笔 API 费用！\n剩余 ${aiPendingTxns.length} 笔提交 AI 分析...");

    if (aiPendingTxns.isEmpty) return txns;

    if (userApiKey.isEmpty) {
      throw Exception('请先在设置中配置你的 DeepSeek API Key！');
    }

    try {
      final response = await http.post(
        Uri.parse('http://127.0.0.1:8000/api/categorize'), 
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          "api_key": userApiKey,
          "transactions": aiPendingTxns,
        }),
      );

      if (response.statusCode == 200) {
        var jsonResponse = jsonDecode(utf8.decode(response.bodyBytes));
        if (jsonResponse['code'] == 200) {
          List<dynamic> aiResults = jsonResponse['data'];
          for (var res in aiResults) {
            var originalTxn = txns.firstWhere((t) => t['id'] == res['id']);
            originalTxn['category'] = res['category'];
          }
          return txns;
        } else {
          throw Exception(jsonResponse['message']);
        }
      } else {
        throw Exception("代理服务器错误: ${response.statusCode}");
      }
    } catch (e) {
      throw Exception("无法连接到代理服务器，请确认 Python 后端已启动。\n报错: $e");
    }
  }

  static Future<void> mergeNewTransactions(List<Map<String, dynamic>> newTxns) async {
    Set<String> existingIds = allTransactions.map((t) => t['id'].toString()).toSet();
    int addedCount = 0;
    var batch = database.batch();
    
    for (var txn in newTxns) {
      if (!existingIds.contains(txn['id'].toString())) {
        allTransactions.add(txn);
        batch.insert('transactions', txn, conflictAlgorithm: ConflictAlgorithm.replace);
        addedCount++;
      }
    }
    await batch.commit(noResult: true);
    allTransactions.sort((a, b) => b['time'].compareTo(a['time']));
  }

  static String getGreeting() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 8));
    final hour = now.hour;
    if (hour < 5) return '夜深了,';
    if (hour < 9) return '早上好,';
    if (hour < 12) return '上午好,';
    if (hour < 14) return '中午好,';
    if (hour < 19) return '下午好,';
    return '晚上好,';
  }

  static List<String> getDynamicFilters() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 8));
    List<String> filters = ['全部', '本周', '本月'];
    for (int m = now.month - 1; m >= 1; m--) {
      filters.add('${m}月');
    }
    filters.add('今年');
    return filters;
  }

  static List<Map<String, dynamic>> getFilteredTransactions() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 8));
    return allTransactions.where((txn) {
      try {
        final timeStr = txn['time'].toString().replaceAll(' ', 'T'); 
        final txnDate = DateTime.parse(timeStr);
        if (currentFilter == '本月') {
          return txnDate.year == now.year && txnDate.month == now.month;
        } else if (currentFilter.endsWith('月') && currentFilter != '本月') {
          int targetMonth = int.parse(currentFilter.replaceAll('月', ''));
          return txnDate.year == now.year && txnDate.month == targetMonth;
        } else if (currentFilter == '今年') {
          return txnDate.year == now.year;
        } else if (currentFilter == '本周') {
          final startOfWeek = now.subtract(Duration(days: now.weekday - 1));
          return txnDate.isAfter(startOfWeek.subtract(const Duration(days: 1)));
        }
        return true;
      } catch(e) { return false; }
    }).toList();
  }

  static IconData getCategoryIcon(String category) {
    switch (category) {
      case '饮食': return Icons.restaurant_rounded;
      case '交通': return Icons.directions_transit_rounded;
      case '住宿': return Icons.hotel_rounded;
      case '购物': return Icons.shopping_bag_rounded;
      case '游戏影音': return Icons.sports_esports_rounded;
      case '医疗': return Icons.local_hospital_rounded;
      case '人情往来': return Icons.card_giftcard_rounded;
      case '居家': return Icons.chair_rounded;
      default: return Icons.receipt_long_rounded;
    }
  }

  static Color getCategoryColor(String category) {
    final palette = [
      const Color(0xFF3B82F6), const Color(0xFF10B981), const Color(0xFFF59E0B),
      const Color(0xFFEF4444), const Color(0xFF8B5CF6), const Color(0xFFEC4899),
      const Color(0xFF06B6D4), const Color(0xFF84CC16), const Color(0xFF64748B),
    ];
    int hash = category.hashCode.abs();
    return palette[hash % palette.length];
  }
}

// ==========================================
// 1. 底部导航栏与主框架
// ==========================================
class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    AppState.onDataChanged = () {
      if (mounted) setState(() {});
    };
  }

  final List<Widget> _pages = [
    const DashboardPage(),
    const TransactionsListPage(), 
    const ImportPage(),
    const SettingsPage(), 
  ];

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      body: _pages[_currentIndex],
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (int index) {
          setState(() => _currentIndex = index);
        },
        backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        elevation: 10,
        shadowColor: Colors.black.withValues(alpha: 0.05),
        indicatorColor: isDark ? const Color(0xFF3730A3).withValues(alpha: 0.5) : const Color(0xFFEEF2FF),
        destinations: [
          NavigationDestination(icon: const Icon(Icons.dashboard_outlined), selectedIcon: const Icon(Icons.dashboard, color: Color(0xFF4F46E5)), label: '概览'),
          NavigationDestination(icon: const Icon(Icons.receipt_long_outlined), selectedIcon: const Icon(Icons.receipt_long, color: Color(0xFF4F46E5)), label: '明细'),
          NavigationDestination(icon: const Icon(Icons.cloud_upload_outlined), selectedIcon: const Icon(Icons.cloud_upload, color: Color(0xFF4F46E5)), label: '导入'),
          NavigationDestination(icon: const Icon(Icons.settings_outlined), selectedIcon: const Icon(Icons.settings, color: Color(0xFF4F46E5)), label: '设置'),
        ],
      ),
    );
  }
}

// ==========================================
// 🌟 商业级设置页：规则引擎、主权管理与外观模式
// ==========================================
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final TextEditingController _keyController = TextEditingController(text: AppState.userApiKey);
  bool _isSaved = false;

  void _saveKey() async {
    await AppState.saveSettings(_keyController.text.trim());
    setState(() => _isSaved = true);
    Future.delayed(const Duration(seconds: 2), () {
      if(mounted) setState(() => _isSaved = false);
    });
  }

  void _showAddRuleDialog() {
    String keyword = '';
    String category = '饮食';
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        title: Text('新增本地规则', style: TextStyle(color: isDark ? Colors.white : Colors.black)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              style: TextStyle(color: isDark ? Colors.white : Colors.black),
              decoration: InputDecoration(
                labelText: '包含关键字 (如: 麦当劳)',
                labelStyle: TextStyle(color: isDark ? Colors.grey : Colors.black54)
              ),
              onChanged: (val) => keyword = val,
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              value: category,
              dropdownColor: isDark ? const Color(0xFF2C2C2E) : Colors.white,
              style: TextStyle(color: isDark ? Colors.white : Colors.black, fontSize: 16),
              decoration: InputDecoration(
                labelText: '自动归类为',
                labelStyle: TextStyle(color: isDark ? Colors.grey : Colors.black54)
              ),
              items: ['饮食', '交通', '住宿', '购物', '游戏影音', '医疗', '人情往来', '居家', '其他']
                  .map((e) => DropdownMenuItem(value: e, child: Text(e))).toList(),
              onChanged: (val) => category = val!,
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          ElevatedButton(
            onPressed: () async {
              if (keyword.isNotEmpty) {
                setState(() {
                  AppState.localRules[keyword] = category;
                });
                await AppState.saveLocalRules();
                if (context.mounted) Navigator.pop(context);
              }
            },
            child: const Text('保存'),
          )
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color cardColor = isDark ? const Color(0xFF1E1E1E) : Colors.white;
    final Color textColor = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color subTextColor = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('偏好与控制中枢', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900, color: textColor, letterSpacing: -0.5)),
          const SizedBox(height: 32),
          
          Text('🎨 外观设置 (主题)', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: subTextColor)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(24)),
            child: ValueListenableBuilder<ThemeMode>(
              valueListenable: AppState.themeNotifier,
              builder: (context, currentMode, child) {
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _buildThemeOption(context, '跟随系统', Icons.brightness_auto_rounded, ThemeMode.system, currentMode, isDark),
                    _buildThemeOption(context, '浅色模式', Icons.light_mode_rounded, ThemeMode.light, currentMode, isDark),
                    _buildThemeOption(context, '深色模式', Icons.dark_mode_rounded, ThemeMode.dark, currentMode, isDark),
                  ],
                );
              },
            ),
          ),
          
          const SizedBox(height: 32),
          Text('🛡️ 安全与隐私 (BYOK)', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: subTextColor)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(24)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('DeepSeek API Key', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: textColor)),
                const SizedBox(height: 8),
                Text('本App采用本地架构。数据将在您的设备本地被脱敏，绝不经过第三方服务器存储。', 
                  style: TextStyle(fontSize: 13, color: subTextColor, height: 1.5)),
                const SizedBox(height: 16),
                TextField(
                  controller: _keyController,
                  obscureText: true,
                  style: TextStyle(color: textColor),
                  decoration: InputDecoration(
                    hintText: 'sk-xxxxxxxxxxxxxxxxxxxx',
                    hintStyle: TextStyle(color: isDark ? const Color(0xFF475569) : const Color(0xFF94A3B8)),
                    filled: true,
                    fillColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                    suffixIcon: IconButton(
                      icon: Icon(_isSaved ? Icons.check_circle_rounded : Icons.save_rounded, color: _isSaved ? const Color(0xFF10B981) : const Color(0xFF4F46E5)),
                      onPressed: _saveKey,
                    )
                  ),
                ),
              ],
            ),
          ),
          
          const SizedBox(height: 32),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('⚙️ 本地规则引擎 (省钱利器)', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: subTextColor)),
              TextButton.icon(
                onPressed: _showAddRuleDialog, 
                icon: const Icon(Icons.add_rounded, size: 18), 
                label: const Text('新增规则')
              )
            ],
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(24)),
            child: ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: AppState.localRules.length,
              separatorBuilder: (c, i) => Divider(height: 1, indent: 16, color: isDark ? const Color(0xFF333333) : const Color(0xFFF1F5F9)),
              itemBuilder: (context, index) {
                String key = AppState.localRules.keys.elementAt(index);
                String cat = AppState.localRules[key]!;
                return ListTile(
                  title: Text('包含 "$key"', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: textColor)),
                  subtitle: Text('👉 自动归类为: $cat', style: TextStyle(fontSize: 12, color: subTextColor)),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline, color: Colors.redAccent, size: 20),
                    onPressed: () {
                      setState(() => AppState.localRules.remove(key));
                      AppState.saveLocalRules();
                    },
                  ),
                );
              },
            ),
          ),

          const SizedBox(height: 32),
          Text('📦 数据主权', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: subTextColor)),
          const SizedBox(height: 12),
          ListTile(
            tileColor: cardColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            leading: const Icon(Icons.delete_sweep_rounded, color: Color(0xFFEF4444)),
            title: Text('清空本地账单数据库', style: TextStyle(fontWeight: FontWeight.bold, color: textColor)),
            subtitle: Text('删除所有缓存在本机的 SQLite 流水数据', style: TextStyle(fontSize: 12, color: subTextColor)),
            onTap: () async {
              setState(() => AppState.allTransactions.clear());
              await AppState.database.delete('transactions'); 
              AppState.onDataChanged?.call();
              if(context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已彻底清空本地数据库')));
            },
          )
        ],
      ),
    );
  }

  Widget _buildThemeOption(BuildContext context, String title, IconData icon, ThemeMode mode, ThemeMode currentMode, bool isDark) {
    bool isSelected = mode == currentMode;
    return GestureDetector(
      onTap: () => AppState.saveThemeMode(mode),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
        decoration: BoxDecoration(
          color: isSelected ? (isDark ? const Color(0xFF3730A3).withValues(alpha: 0.3) : const Color(0xFFEEF2FF)) : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          children: [
            Icon(icon, color: isSelected ? const Color(0xFF4F46E5) : (isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8)), size: 24),
            const SizedBox(height: 6),
            Text(title, style: TextStyle(
              fontSize: 12, 
              fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
              color: isSelected ? const Color(0xFF4F46E5) : (isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B))
            )),
          ],
        ),
      ),
    );
  }
}

// ==========================================
// 2. 导入账单页面
// ==========================================
class ImportPage extends StatefulWidget {
  const ImportPage({super.key});

  @override
  State<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<ImportPage> {
  String _statusMessage = "本地脱敏解析，智能拦截分类\n完美支持支付宝 CSV 与微信 XLSX";

  Future<void> _pickAndUploadFile() async {
    try {
      const XTypeGroup typeGroup = XTypeGroup(label: '账单数据文件', extensions: <String>['csv', 'xlsx', 'xls']);
      final XFile? file = await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);

      if (file == null) return;

      setState(() {
        AppState.isLoading = true;
        _statusMessage = "⚙️ 正在本地解析文件结构...";
      });

      List<Map<String, dynamic>> rawTxns = await AppState.parseFileLocally(file);

      setState(() {
        _statusMessage = "🧠 启动引擎：正在经过本地规则拦截...";
      });

      List<Map<String, dynamic>> categorizedTxns = await AppState.categorizeViaProxy(rawTxns, (progressMsg) {
        if (mounted) setState(() => _statusMessage = progressMsg);
      });

      int oldCount = AppState.allTransactions.length;
      await AppState.mergeNewTransactions(categorizedTxns);
      int added = AppState.allTransactions.length - oldCount;
      
      setState(() {
        _statusMessage = "🎉 入库成功！本次新增 $added 笔记录。\n数据已永久写入本地 SQLite 数据库。";
      });
      AppState.onDataChanged?.call();
      
    } catch (e) {
      setState(() => _statusMessage = "❌ 操作失败\n$e");
    } finally {
      setState(() => AppState.isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: const Color(0xFF4F46E5).withValues(alpha: 0.15), blurRadius: 30, spreadRadius: 5)]
                ),
                child: const Icon(Icons.shield_rounded, size: 70, color: Color(0xFF4F46E5)), 
              ),
              const SizedBox(height: 32),
              Text("多源安全导入", style: TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: isDark ? Colors.white : const Color(0xFF0F172A))),
              const SizedBox(height: 16),
              Text(_statusMessage, textAlign: TextAlign.center, style: TextStyle(fontSize: 15, color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B), height: 1.6)),
              const SizedBox(height: 48),
              SizedBox(
                width: double.infinity, height: 56,
                child: ElevatedButton(
                  onPressed: AppState.isLoading ? null : _pickAndUploadFile,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: isDark ? const Color(0xFF334155) : const Color(0xFF0F172A), 
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    elevation: 8, shadowColor: const Color(0xFF0F172A).withValues(alpha: 0.4),
                  ),
                  child: AppState.isLoading
                      ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 3))
                      : const Text("选择 Excel / 支付宝 CSV 导入", style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ==========================================
// 3. 核心概览页
// ==========================================
class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  final Set<String> _expandedCategories = {};

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color subTextColor = isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    final Color cardColor = isDark ? const Color(0xFF1E1E1E) : Colors.white;

    if (AppState.allTransactions.isEmpty) {
      return SafeArea(
        child: Center(
          child: Text('数字账本空空如也\n请先去【导入】页面上传账单文件。', textAlign: TextAlign.center, style: TextStyle(fontSize: 16, color: subTextColor, height: 1.5)),
        ),
      );
    }

    final List<String> dynamicFilters = AppState.getDynamicFilters();
    List<Map<String, dynamic>> displayTransactions = AppState.getFilteredTransactions();
    double totalAmount = 0;
    Map<String, double> categorySums = {};
    
    for (var txn in displayTransactions) {
      double amount = (txn['amount'] as num).toDouble();
      totalAmount += amount;
      String category = txn['category'] ?? '其他';
      categorySums[category] = (categorySums[category] ?? 0) + amount;
    }

    List<CategoryData> chartData = [];
    categorySums.forEach((key, value) {
      chartData.add(CategoryData(key, value, AppState.getCategoryColor(key)));
    });
    chartData.sort((a, b) => b.amount.compareTo(a.amount));

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 16.0),
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(AppState.getGreeting(), style: TextStyle(fontSize: 16, color: subTextColor)),
                  const SizedBox(height: 4),
                  Text('财务大盘', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900, color: textColor, letterSpacing: -0.5)),
                ],
              ),
              CircleAvatar(backgroundColor: cardColor, radius: 24, child: Icon(Icons.face_retouching_natural_rounded, color: isDark ? Colors.white70 : Colors.grey[800], size: 28))
            ],
          ),
          const SizedBox(height: 20),

          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: isDark ? [const Color(0xFF1E1E1E), const Color(0xFF121212)] : [const Color(0xFF1E293B), const Color(0xFF0F172A)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(28),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: isDark ? 0.8 : 0.4), blurRadius: 20, offset: const Offset(0, 10))],
            ),
            child: Stack(
              children: [
                Positioned(right: -30, top: -30, child: Container(width: 120, height: 120, decoration: BoxDecoration(shape: BoxShape.circle, color: Colors.white.withValues(alpha: 0.03)))),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('总支出 (元)', style: TextStyle(color: Color(0xFF94A3B8), fontSize: 15, fontWeight: FontWeight.w500)),
                        Container(
                          height: 32,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(16)),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              value: AppState.currentFilter,
                              icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white, size: 18),
                              dropdownColor: const Color(0xFF1E293B),
                              style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold),
                              onChanged: (String? newValue) {
                                if (newValue != null) setState(() => AppState.currentFilter = newValue);
                              },
                              items: dynamicFilters.map<DropdownMenuItem<String>>((String value) {
                                return DropdownMenuItem<String>(value: value, child: Text(value));
                              }).toList(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '¥ ${totalAmount.toStringAsFixed(2)}',
                      style: const TextStyle(color: Colors.white, fontSize: 42, fontWeight: FontWeight.w900, letterSpacing: 0.5),
                    ),
                    const SizedBox(height: 20),
                    Row(
                      children: [
                        const Icon(Icons.analytics_rounded, color: Color(0xFF38BDF8), size: 18),
                        const SizedBox(width: 8),
                        Text('共计 ${displayTransactions.length} 笔消费', style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 14, fontWeight: FontWeight.w600)),
                      ],
                    )
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),

          Text('支出构成', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: textColor)),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: cardColor,
              borderRadius: BorderRadius.circular(28),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.02), blurRadius: 20, offset: const Offset(0, 8))],
            ),
            child: Column(
              children: [
                if (totalAmount > 0) ...[
                  SizedBox(
                    height: 180,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SizedBox(
                          width: 160, height: 160,
                          child: CustomPaint(painter: StereoDonutChartPainter(data: chartData, total: totalAmount, isDark: isDark)),
                        ),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('合计', style: TextStyle(fontSize: 13, color: subTextColor)),
                            const SizedBox(height: 2),
                            Text('¥${totalAmount.toStringAsFixed(0)}', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: textColor)),
                          ],
                        )
                      ],
                    ),
                  ),
                  const SizedBox(height: 32),
                  
                  ...chartData.map((item) {
                    final percentage = (item.amount / totalAmount);
                    final percentageStr = (percentage * 100).toStringAsFixed(1);
                    final isExpanded = _expandedCategories.contains(item.name);
                    
                    final catTxns = displayTransactions.where((t) => (t['category'] ?? '其他') == item.name).toList();
                    Map<String, Map<String, dynamic>> merchantAgg = {};
                    for (var txn in catTxns) {
                      String merchant = txn['counterparty'].toString();
                      double amt = (txn['amount'] as num).toDouble();
                      if (merchantAgg.containsKey(merchant)) {
                        merchantAgg[merchant]!['amount'] += amt;
                        merchantAgg[merchant]!['count'] += 1;
                      } else {
                        merchantAgg[merchant] = {'merchant': merchant, 'amount': amt, 'count': 1};
                      }
                    }
                    List<Map<String, dynamic>> aggregatedList = merchantAgg.values.toList();
                    aggregatedList.sort((a, b) => (b['amount'] as double).compareTo(a['amount'] as double));

                    return GestureDetector(
                      onTap: () {
                        setState(() {
                          if (isExpanded) _expandedCategories.remove(item.name);
                          else _expandedCategories.add(item.name);
                        });
                      },
                      child: Container(
                        color: Colors.transparent, 
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(color: item.color.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10)),
                                  child: Icon(AppState.getCategoryIcon(item.name), color: item.color, size: 18),
                                ),
                                const SizedBox(width: 12),
                                Text(item.name, style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: isDark ? const Color(0xFFF1F5F9) : const Color(0xFF1E293B))),
                                const SizedBox(width: 4),
                                Icon(isExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded, color: const Color(0xFF94A3B8), size: 18),
                                const Spacer(),
                                Text('¥${item.amount.toStringAsFixed(2)}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: textColor)),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 45,
                                  child: Text('$percentageStr%', textAlign: TextAlign.right, style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: subTextColor)),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: percentage,
                                backgroundColor: isDark ? const Color(0xFF333333) : const Color(0xFFF1F5F9),
                                color: item.color,
                                minHeight: 6,
                              ),
                            ),
                            AnimatedCrossFade(
                              duration: const Duration(milliseconds: 250),
                              crossFadeState: isExpanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
                              firstChild: const SizedBox(width: double.infinity, height: 0),
                              secondChild: Container(
                                margin: const EdgeInsets.only(top: 12),
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFF8FAFC),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(color: isDark ? const Color(0xFF333333) : const Color(0xFFF1F5F9)),
                                ),
                                child: Column(
                                  children: aggregatedList.map((agg) {
                                    String merchant = agg['merchant'];
                                    double totalAmt = agg['amount'];
                                    int count = agg['count'];
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 12.0),
                                      child: Row(
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                            decoration: BoxDecoration(color: isDark ? const Color(0xFF3F3F46) : const Color(0xFFE2E8F0), borderRadius: BorderRadius.circular(6)),
                                            child: Text('$count 笔', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF475569))),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Text(merchant, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF334155), fontWeight: FontWeight.w600)),
                                          ),
                                          Text('¥${totalAmt.toStringAsFixed(2)}', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: textColor)),
                                        ],
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            )
                          ],
                        ),
                      ),
                    );
                  }).toList(),
                ] else 
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Text("该时间段无账单数据", style: TextStyle(color: Colors.grey)),
                  )
              ],
            ),
          ),
          const SizedBox(height: 60),
        ],
      ),
    );
  }
}

// ==========================================
// 4. 明细列表页 
// ==========================================
class TransactionsListPage extends StatefulWidget {
  const TransactionsListPage({super.key});
  @override
  State<TransactionsListPage> createState() => _TransactionsListPageState();
}

class _TransactionsListPageState extends State<TransactionsListPage> {
  String _formatDateHeader(String dateStr) {
    try {
      DateTime dt = DateTime.parse(dateStr);
      List<String> weekdays = ['一', '二', '三', '四', '五', '六', '日'];
      final now = DateTime.now().toUtc().add(const Duration(hours: 8));
      if (dt.year == now.year && dt.month == now.month && dt.day == now.day) return '今天';
      final yesterday = now.subtract(const Duration(days: 1));
      if (dt.year == yesterday.year && dt.month == yesterday.month && dt.day == yesterday.day) return '昨天';
      return '${dt.month}月${dt.day}日 星期${weekdays[dt.weekday - 1]}';
    } catch(e) { return dateStr; }
  }

  void _showEditCategorySheet(BuildContext context, Map<String, dynamic> txn) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    String selectedCategory = txn['category'] ?? '其他';
    bool saveAsRule = true;
    final List<String> categories = ['饮食', '交通', '住宿', '购物', '游戏影音', '医疗', '人情往来', '居家', '其他'];

    showModalBottomSheet(
      context: context,
      backgroundColor: isDark ? const Color(0xFF1E1E1E) : Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return Padding(
              padding: EdgeInsets.only(
                left: 24.0, right: 24.0, top: 24.0, 
                bottom: MediaQuery.of(context).viewInsets.bottom + 24.0
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('修改分类', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: isDark ? Colors.white : Colors.black)),
                  const SizedBox(height: 8),
                  Text('交易对象：${txn['counterparty']}', style: TextStyle(fontSize: 14, color: isDark ? Colors.grey[400] : Colors.grey[700])),
                  const SizedBox(height: 24),
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: categories.map((cat) {
                      final isSelected = selectedCategory == cat;
                      return ChoiceChip(
                        label: Text(cat),
                        selected: isSelected,
                        onSelected: (selected) {
                          if(selected) setSheetState(() => selectedCategory = cat);
                        },
                        selectedColor: const Color(0xFF4F46E5).withOpacity(0.2),
                        labelStyle: TextStyle(color: isSelected ? const Color(0xFF4F46E5) : (isDark ? Colors.white : Colors.black)),
                        backgroundColor: isDark ? const Color(0xFF2C2C2E) : Colors.grey[200],
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        side: BorderSide.none,
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    children: [
                      Checkbox(
                        value: saveAsRule,
                        onChanged: (val) => setSheetState(() => saveAsRule = val ?? true),
                        activeColor: const Color(0xFF4F46E5),
                      ),
                      Expanded(
                        child: Text('将 "${txn['counterparty']}" 永久归类为 "$selectedCategory" 并加入规则引擎', 
                          style: TextStyle(fontSize: 13, color: isDark ? Colors.grey[400] : Colors.grey[700])
                        )
                      )
                    ],
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF4F46E5),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))
                      ),
                      onPressed: () async {
                        txn['category'] = selectedCategory;
                        await AppState.database.update('transactions', txn, where: 'id = ?', whereArgs: [txn['id']]);
                        if (saveAsRule && txn['counterparty'].toString().isNotEmpty) {
                          AppState.localRules[txn['counterparty']] = selectedCategory;
                          await AppState.saveLocalRules();
                        }
                        AppState.onDataChanged?.call();
                        if (context.mounted) Navigator.pop(context);
                      },
                      child: const Text('保存修改', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    )
                  )
                ],
              )
            );
          }
        );
      }
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : const Color(0xFF0F172A);
    final Color cardColor = isDark ? const Color(0xFF1E1E1E) : Colors.white;

    List<Map<String, dynamic>> displayTransactions = AppState.getFilteredTransactions();
    final List<String> dynamicFilters = AppState.getDynamicFilters();

    Map<String, List<Map<String, dynamic>>> groupedTxns = {};
    for (var txn in displayTransactions) {
      String dateKey = txn['time'].toString().substring(0, 10); 
      if (!groupedTxns.containsKey(dateKey)) groupedTxns[dateKey] = [];
      groupedTxns[dateKey]!.add(txn);
    }

    List<String> sortedDates = groupedTxns.keys.toList();
    sortedDates.sort((a, b) => b.compareTo(a));

    return SafeArea(
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            color: isDark ? const Color(0xFF121212) : const Color(0xFFF2F2F7),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('账单明细', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w900, color: textColor, letterSpacing: -0.5)),
                Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(18), boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.03), blurRadius: 4, offset: const Offset(0, 2))]),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: AppState.currentFilter,
                      icon: Icon(Icons.keyboard_arrow_down_rounded, color: textColor, size: 18),
                      dropdownColor: isDark ? const Color(0xFF2C2C2E) : Colors.white,
                      style: TextStyle(color: textColor, fontSize: 14, fontWeight: FontWeight.w800),
                      onChanged: (String? newValue) {
                        if (newValue != null) setState(() { AppState.currentFilter = newValue; AppState.onDataChanged?.call(); });
                      },
                      items: dynamicFilters.map<DropdownMenuItem<String>>((String value) {
                        return DropdownMenuItem<String>(value: value, child: Text(value));
                      }).toList(),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: displayTransactions.isEmpty
            ? Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.receipt_long_rounded, size: 64, color: isDark ? const Color(0xFF333333) : const Color(0xFFCBD5E1)),
                    const SizedBox(height: 16),
                    Text('当前时间段没有账单记录', style: TextStyle(color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8), fontSize: 16, fontWeight: FontWeight.w500)),
                  ],
                )
              )
            : ListView.builder(
                padding: const EdgeInsets.only(left: 16, right: 16, bottom: 40),
                itemCount: sortedDates.length,
                itemBuilder: (context, index) {
                  String dateKey = sortedDates[index];
                  List<dynamic> dailyItems = groupedTxns[dateKey]!;
                  
                  double dailyTotal = 0;
                  for(var item in dailyItems) { dailyTotal += (item['amount'] as num).toDouble(); }

                  return Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(left: 8, bottom: 8, right: 8),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(_formatDateHeader(dateKey), style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569))),
                              Text('支出 ¥${dailyTotal.toStringAsFixed(2)}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8))),
                            ],
                          ),
                        ),
                        Container(
                          decoration: BoxDecoration(
                            color: cardColor,
                            borderRadius: BorderRadius.circular(24),
                            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.02), blurRadius: 10, offset: const Offset(0, 4))],
                          ),
                          child: Column(
                            children: List.generate(dailyItems.length, (i) {
                              var txn = dailyItems[i];
                              final category = txn['category'] ?? '其他';
                              Color itemColor = AppState.getCategoryColor(category);

                              String shortTime = txn['time'].toString();
                              if (shortTime.length >= 16) shortTime = shortTime.substring(11, 16); 

                              Widget itemRow = InkWell(
                                onTap: () => _showEditCategorySheet(context, txn),
                                borderRadius: BorderRadius.circular(24),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                                  child: Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(12),
                                        decoration: BoxDecoration(color: itemColor.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(16)),
                                        child: Icon(AppState.getCategoryIcon(category), color: itemColor, size: 22),
                                      ),
                                      const SizedBox(width: 16),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(txn['counterparty'].toString(), style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: isDark ? const Color(0xFFF1F5F9) : const Color(0xFF1E293B)), maxLines: 1, overflow: TextOverflow.ellipsis,),
                                            const SizedBox(height: 4),
                                            Text('$category · $shortTime', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8))),
                                          ],
                                        ),
                                      ),
                                      Text('-¥${txn['amount']}', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w900, color: textColor, letterSpacing: -0.5)),
                                    ],
                                  ),
                                ),
                              );

                              if (i < dailyItems.length - 1) {
                                return Column(
                                  children: [itemRow, Divider(height: 1, thickness: 1, color: isDark ? const Color(0xFF333333) : const Color(0xFFF1F5F9), indent: 64, endIndent: 16)],
                                );
                              } else {
                                return itemRow;
                              }
                            }),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
          ),
        ],
      ),
    );
  }
}

class CategoryData {
  final String name;
  final double amount;
  final Color color;
  CategoryData(this.name, this.amount, this.color);
}

class StereoDonutChartPainter extends CustomPainter {
  final List<CategoryData> data;
  final double total;
  final bool isDark; 
  StereoDonutChartPainter({required this.data, required this.total, required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    if (total == 0) return;
    double startAngle = -math.pi / 2;
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    const strokeWidth = 30.0; 
    
    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..color = isDark ? const Color(0xFF333333) : const Color(0xFFF1F5F9);
    canvas.drawCircle(rect.center, rect.width / 2 - strokeWidth / 2, trackPaint);

    final shadowPaint = Paint()..style = PaintingStyle.stroke..strokeWidth = strokeWidth..strokeCap = StrokeCap.round..color = Colors.black.withValues(alpha: 0.15)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8);
    for (var item in data) {
      final sweepAngle = (item.amount / total) * 2 * math.pi;
      canvas.drawArc(rect.deflate(strokeWidth / 2).shift(const Offset(2, 4)), startAngle, math.max(0.01, sweepAngle - 0.08), false, shadowPaint);
      startAngle += sweepAngle;
    }

    startAngle = -math.pi / 2;
    final paint = Paint()..style = PaintingStyle.stroke..strokeWidth = strokeWidth..strokeCap = StrokeCap.round;
    for (var item in data) {
      final sweepAngle = (item.amount / total) * 2 * math.pi;
      paint.color = item.color;
      canvas.drawArc(rect.deflate(strokeWidth / 2), startAngle, math.max(0.01, sweepAngle - 0.08), false, paint);
      startAngle += sweepAngle;
    }
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => true;
}