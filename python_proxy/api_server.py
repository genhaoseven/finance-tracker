from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel
from typing import List
import uvicorn
from openai import OpenAI
import sqlite3
import logging

# ==========================================
# 0. 配置日志
# ==========================================
logging.basicConfig(level=logging.INFO, format='%(asctime)s - %(levelname)s - %(message)s')
logger = logging.getLogger(__name__)

# ==========================================
# 1. 核心应用与跨域配置
# ==========================================
app = FastAPI(title="极简记账 Pro - AI 代理引擎")

# 虽然是 Windows 原生端请求，但保留跨域设置以防万一
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)


# ==========================================
# 2. 数据通信模型 (严格对接 Flutter)
# ==========================================
class TransactionItem(BaseModel):
    id: str
    time: str
    amount: float
    counterparty: str
    description: str
    category: str = "待分类"


class CategorizeRequest(BaseModel):
    api_key: str
    transactions: List[TransactionItem]


# ==========================================
# 3. 本地 SQLite 缓存字典初始化
# ==========================================
# 作用：同一个商户只调一次大模型，极大地节省 API 费用和响应时间
conn = sqlite3.connect("finance_dict.db", check_same_thread=False)
cursor = conn.cursor()

# 🌟 新增：自动检测并修复旧版数据库字段冲突
try:
    cursor.execute('SELECT category FROM category_cache LIMIT 1')
except sqlite3.OperationalError:
    logger.warning("⚠️ 检测到旧版本数据库结构，正在自动重置表结构...")
    cursor.execute('DROP TABLE IF EXISTS category_cache')

cursor.execute('''
    CREATE TABLE IF NOT EXISTS category_cache (
        counterparty TEXT PRIMARY KEY, 
        category TEXT
    )
''')
conn.commit()


# ==========================================
# 4. 🌟 核心路由接口：供 Flutter 调用的门
# ==========================================
@app.post("/api/categorize")
async def categorize_transactions(req: CategorizeRequest):
    logger.info(f"📥 收到前端发来的 {len(req.transactions)} 条脱敏数据待分类...")

    if not req.api_key:
        return {"code": 400, "message": "API Key 不能为空", "data": []}

    client = OpenAI(api_key=req.api_key, base_url="https://api.deepseek.com")
    valid_categories = ['饮食', '交通', '住宿', '购物', '游戏影音', '医疗', '人情往来', '居家', '其他']

    result_txns = []
    ai_call_count = 0
    cache_hit_count = 0

    for txn in req.transactions:
        # 1. 清洗商户名
        clean_name = txn.counterparty.strip()
        if not clean_name:
            txn.category = "其他"
            result_txns.append(txn.dict())
            continue

        # 2. 查询本地 SQLite 字典缓存 (省钱策略)
        cursor.execute('SELECT category FROM category_cache WHERE counterparty = ?', (clean_name,))
        cached_result = cursor.fetchone()

        if cached_result:
            txn.category = cached_result[0]
            cache_hit_count += 1
            logger.info(f"  [⚡ 缓存秒出] {clean_name} -> {txn.category}")
        else:
            # 3. 缓存未命中，调用 DeepSeek 大模型
            prompt = f"这是一笔个人支出。交易对方是'{txn.counterparty}'，商品说明是'{txn.description}'。请从以下类别中选出一个最合适的：{valid_categories}。只回复类别名，不要任何废话。"
            try:
                response = client.chat.completions.create(
                    model="deepseek-chat",
                    messages=[{"role": "user", "content": prompt}],
                    temperature=0.0,
                    max_tokens=10
                )
                ai_call_count += 1
                cat = response.choices[0].message.content.strip().replace('"', '').replace("'", '').replace('【',
                                                                                                            '').replace(
                    '】', '')
                txn.category = cat if cat in valid_categories else "其他"

                # 4. 写入缓存，下次免费
                cursor.execute('INSERT OR REPLACE INTO category_cache (counterparty, category) VALUES (?, ?)',
                               (clean_name, txn.category))
                conn.commit()
                logger.info(f"  [🧠 AI判定] {clean_name} -> {txn.category}")
            except Exception as e:
                logger.error(f"  [❌ AI 调用失败] {e}")
                txn.category = "其他"

        result_txns.append(txn.dict())

    logger.info(f"✅ 处理完毕！缓存命中: {cache_hit_count}条，大模型调用: {ai_call_count}条。")
    return {"code": 200, "message": "success", "data": result_txns}


if __name__ == "__main__":
    logger.info("🚀 极简记账 Pro - 本地代理引擎启动在 http://127.0.0.1:8000")
    uvicorn.run(app, host="0.0.0.0", port=8000)