import os
import io
import re
import random
import base64
import hashlib
import time
import psycopg2
import traceback
import requests
import mercadopago
from collections import defaultdict, deque
from functools import wraps
from flask import Flask, request, jsonify
from werkzeug.security import generate_password_hash, check_password_hash
from PIL import Image, ImageOps

app = Flask(__name__)

# ==============================================================================
# BANCO DE CURADORIA, AUDITORIA DE COMBINACOES E MODO LABORATORIO (DENTAL SMILE)
# ==============================================================================
PROMPT_GOLD_HASH = "72574d78fc25"
PROMPT_VERSION_PADRAO = "v1.2-gold-72574d78fc25"
RESOLUCAO_PADRAO = "2 MP"
SEED_GOLD = 561870

USAR_POOL_PREMIUM = False
SEED_FIXA_TESTE = None

# Protecao por variaveis de ambiente: em producao LAB_MODE inicia False e cobra creditos
LAB_MODE = (os.environ.get("LAB_MODE", "false").strip().lower() == "true")
LAB_COBRAR_CREDITOS = (os.environ.get("LAB_COBRAR_CREDITOS", "true").strip().lower() == "true")

# Parametros estatisticos de curadoria
MIN_AVALIACOES_DECISAO = 5
MIN_AVALIACOES_AUTO_PROMOCAO = 10
MEDIA_PRIOR_BAYESIANA = 4.0

SEEDS_PREMIUM_INICIAIS = [
    (SEED_GOLD, "OURO", "DS-104 / DS-105 / DS-111 / DS-112: fechamento de diastema e estabilidade com prompt v1.2"),
    (677438, "OBSERVACAO", "DS-104/105: excelente cor e alinhamento (validar no prompt curto)"),
    (965732, "OBSERVACAO", "DS-104/105: excelente cor e alinhamento (validar no prompt curto)"),
]

SEEDS_BLOQUEADAS_INICIAIS = [
    (196772, "BLOQUEADA", "Simulacao #3 (DS-101, 4MP): nao fechou diastema central"),
    (222222, "BLOQUEADA", "Gerou barba fantasma e alteracoes faciais"),
    (333333, "BLOQUEADA", "Resultados clinicos inconsistentes"),
]

COMBINACOES_INICIAIS = [
    ("DS-104", SEED_GOLD, PROMPT_GOLD_HASH, RESOLUCAO_PADRAO, "OURO", "Combinacao ouro inicial: fechamento de diastema e estabilidade em 2 MP", True),
]

CASOS_INICIAIS = [
    ("DS-104", "Diastema Central", "DIASTEMA", "Caso de referencia para fechamento de diastema interincisal"),
]

SEEDS_PREMIUM = [item[0] for item in SEEDS_PREMIUM_INICIAIS]
SEEDS_BLOQUEADAS = {item[0] for item in SEEDS_BLOQUEADAS_INICIAIS}

# Cache em memoria do catalogo de seeds (TTL: 5 minutos)
CACHE_SEEDS_TTL = 300
CACHE_SEEDS = {
    "ativas": None,
    "bloqueadas": None,
    "timestamp": 0.0
}

def invalidar_cache_seeds():
    CACHE_SEEDS["ativas"] = None
    CACHE_SEEDS["bloqueadas"] = None
    CACHE_SEEDS["timestamp"] = 0.0

@app.route('/', methods=['GET', 'HEAD'])
def health_check():
    return "Dental Smile Backend OK", 200

DATABASE_URL = os.environ.get("DATABASE_URL")
RESEND_API_KEY = os.environ.get("RESEND_API_KEY")
ADMIN_API_KEY = (os.environ.get("ADMIN_API_KEY") or "").strip()
REDIS_URL = (os.environ.get("REDIS_URL") or "").strip()

CREDITOS_INICIAIS_NOVO_APARELHO = 1

mp_access_token = os.environ.get("MP_ACCESS_TOKEN", "").strip()
if not mp_access_token:
    print("ATENCAO: MP_ACCESS_TOKEN nao foi encontrado nas variaveis de ambiente!")
else:
    print(f"Mercado Pago inicializado com token: {mp_access_token[:10]}...")

if not ADMIN_API_KEY:
    print("AVISO SEGURANCA: ADMIN_API_KEY nao configurada. Configure no Render para proteger rotas administrativas.")

sdk = mercadopago.SDK(mp_access_token)

# ==============================================================================
# SEGURANCA: RATE LIMITING + AUTENTICACAO ADMIN + HASH DE SENHA + AUDITORIA
# ==============================================================================
_RATE_BUCKETS = defaultdict(deque)

def obter_ip_cliente():
    forwarded = request.headers.get("X-Forwarded-For", "")
    if forwarded:
        return forwarded.split(",")[0].strip()
    return request.remote_addr or "unknown_ip"

def verificar_rate_limit(escopo, limite, janela_segundos, identificador_extra=""):
    agora = time.time()
    chave = f"{escopo}:{obter_ip_cliente()}:{identificador_extra}"
    fila = _RATE_BUCKETS[chave]
    while fila and (agora - fila[0]) > janela_segundos:
        fila.popleft()
    if len(fila) >= limite:
        return False
    fila.append(agora)
    return True

def rate_limit(escopo, limite, janela_segundos):
    def decorator(fn):
        @wraps(fn)
        def wrapper(*args, **kwargs):
            if not verificar_rate_limit(escopo, limite, janela_segundos):
                return jsonify({
                    "success": False,
                    "error": "Muitas requisicoes em pouco tempo. Aguarde alguns instantes e tente novamente."
                }), 429
            return fn(*args, **kwargs)
        return wrapper
    return decorator

def exigir_admin(fn):
    @wraps(fn)
    def wrapper(*args, **kwargs):
        if not ADMIN_API_KEY:
            return fn(*args, **kwargs)
        chave_recebida = (
            request.headers.get("X-Admin-Key")
            or request.args.get("admin_key")
            or ""
        ).strip()
        if not chave_recebida:
            body = request.get_json(force=True, silent=True) or {}
            chave_recebida = str(body.get("admin_key") or "").strip()
        if chave_recebida != ADMIN_API_KEY:
            return jsonify({"success": False, "error": "Acesso administrativo nao autorizado."}), 401
        return fn(*args, **kwargs)
    return wrapper

def gerar_hash_senha(senha_plana):
    return generate_password_hash(senha_plana, method="pbkdf2:sha256")

def verificar_senha_segura(senha_armazenada, senha_informada):
    """Valida hash pbkdf2/scrypt ou senha legada em texto puro (com sinalizacao para migrar)."""
    if not senha_armazenada or not senha_informada:
        return False, False
    if senha_armazenada.startswith(("pbkdf2:", "scrypt:")):
        return check_password_hash(senha_armazenada, senha_informada), False
    return (senha_armazenada == senha_informada), True

def registrar_auditoria_admin(acao, alvo_usuario=None, valor=None, detalhes=None):
    try:
        ip = obter_ip_cliente()
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO auditoria_admin (acao, alvo_usuario, valor, detalhes, ip)
                    VALUES (%s, %s, %s, %s, %s);
                """, (acao, alvo_usuario, valor, detalhes, ip))
        conn.close()
    except Exception as e:
        print(f"Aviso ao gravar auditoria_admin: {e}")

# Tabela oficial de pacotes comerciais em producao
TABELA_PACOTES = {
    '10': {'creditos': 10, 'valor': '89.90', 'titulo': 'Pacote 10 Creditos Dental Smile'},
    '30': {'creditos': 30, 'valor': '229.90', 'titulo': 'Pacote 30 Creditos Dental Smile'},
    '100': {'creditos': 100, 'valor': '669.90', 'titulo': 'Pacote 100 Creditos Dental Smile'}
}

# Referencia de tons (1 a 29) e faixas alvo para BL1-BL4 (Vita Bleach Guide)
SHADE_MAP = {
     1: "0M1",
     2: "0M2",
     3: "0M3",
     4: "1M1",
     5: "1M2",
     6: "1M3",
     7: "2L1.5",
     8: "2L2.5",
     9: "2M1",
    10: "2M2",
    11: "2M3",
    12: "2R1.5",
    13: "2R2.5",
    14: "3L1.5",
    15: "3L2.5",
    16: "3M1",
    17: "3M2",
    18: "3M3",
    19: "3R1.5",
    20: "3R2.5",
    21: "4L1.5",
    22: "4L2.5",
    23: "4M1",
    24: "4M2",
    25: "4M3",
    26: "4R1.5",
    27: "4R2.5",
    28: "5M2",
    29: "5M3"
}

ESCALA_BL_REFERENCIA = {
    'bl1': {'indices': [1], 'tons': [SHADE_MAP[1]]},
    'bl2': {'indices': [2, 4], 'tons': [SHADE_MAP[2], SHADE_MAP[4]]},
    'bl3': {'indices': [5, 9], 'tons': [SHADE_MAP[5], SHADE_MAP[9]]},
    'bl4': {'indices': [17, 19], 'tons': [SHADE_MAP[17], SHADE_MAP[19]]},
}

def normalizar_cor_bl(raw_color):
    texto = str(raw_color or 'bl2').strip().lower()
    for chave in ('bl1', 'bl2', 'bl3', 'bl4'):
        if texto == chave or texto.startswith(f"{chave} ") or texto.startswith(f"{chave}-"):
            return chave
    return 'bl2'

def normalizar_resolucao(raw_res):
    texto = str(raw_res or RESOLUCAO_PADRAO).strip().lower()
    if texto in ("2 mp", "2mp", "2_mp", "2"):
        return "2 MP"
    if texto in ("4 mp", "4mp", "4_mp", "4"):
        return "4 MP"
    return RESOLUCAO_PADRAO

def normalizar_prompt_version(raw_ver):
    texto = str(raw_ver or "").strip().lower()
    if texto in ("v1.0", "1.0"):
        return "v1.0"
    if texto in ("v1.1", "1.1"):
        return "v1.1"
    if texto in ("v1.2", "1.2") or texto.startswith("v1.2"):
        return PROMPT_VERSION_PADRAO
    return PROMPT_VERSION_PADRAO

def normalizar_caso_referencia(raw_caso):
    """Padroniza codigos clinicos (ex: 'ds104', 'DS 104', 'ds-104' -> 'DS-104')."""
    texto = str(raw_caso or "").strip().upper()
    if not texto:
        return ""
    m = re.match(r"^([A-Z]{2,6})[\s\-_]*(\d{1,6})$", texto)
    if m:
        return f"{m.group(1)}-{m.group(2)}"[:40]
    return re.sub(r"\s+", "-", texto)[:40]

# ==============================================================================
# TEMPLATES DE PROMPT CONGELADOS (HASH DETERMINISTICO POR TEMPLATE)
# ==============================================================================
DESCRICAO_COR_CURTA = {
    'bl1': "BL1 ultra bright white porcelain veneers.",
    'bl2': "BL2 light bright porcelain veneers, slightly softer and less bright than BL1.",
    'bl3': "BL3 natural medium-light shade porcelain veneers, noticeably less bright than BL1.",
    'bl4': "BL4 warm natural ivory porcelain veneers, soft natural shade, not stark white.",
}

PROMPT_TEMPLATE_V1_0 = """Dental veneer simulation.

{cor_linha}

Preserve face, lips, gingiva, and natural facial proportions."""

PROMPT_TEMPLATE_V1_1 = """Dental veneer simulation.
Close visible diastemas and align upper incisors naturally.

{cor_linha}

Modify visible teeth only.
Preserve face, lips, and gingiva."""

PROMPT_TEMPLATE_V1_2_GOLD = """Dental veneer simulation.

Priority task: close interincisal diastema completely.
Do not leave any visible space between upper central incisors.
This requirement is more important than maintaining original tooth width.

Close all visible diastemas completely.
Upper central incisors must touch with ideal interproximal contacts.
No visible gap or space between upper central incisors.
Widen veneers as needed to close gaps.

{cor_linha}

Modify visible teeth only.

Preserve face.
Preserve lips.
Preserve gingiva."""

def obter_template_por_versao(versao_efetiva):
    if versao_efetiva == "v1.0":
        return PROMPT_TEMPLATE_V1_0
    if versao_efetiva == "v1.1":
        return PROMPT_TEMPLATE_V1_1
    return PROMPT_TEMPLATE_V1_2_GOLD

def calcular_prompt_hash_template(prompt_template):
    """Hash imutavel do template; para v1.2-gold preserva exatamente 72574d78fc25."""
    if prompt_template == PROMPT_TEMPLATE_V1_2_GOLD:
        return PROMPT_GOLD_HASH
    bl1_render = prompt_template.replace("{cor_linha}", DESCRICAO_COR_CURTA['bl1'])
    return hashlib.sha256(bl1_render.encode("utf-8")).hexdigest()[:12]

def renderizar_prompt(prompt_template, selected_color):
    cor_norm = normalizar_cor_bl(selected_color)
    cor_linha = DESCRICAO_COR_CURTA.get(cor_norm, DESCRICAO_COR_CURTA['bl2'])
    if "{cor_linha}" in prompt_template:
        return prompt_template.replace("{cor_linha}", cor_linha)
    return prompt_template

def registrar_prompt_catalogo(cur, p_hash, versao, prompt_template=None, descricao=None):
    if not p_hash:
        return
    is_gold = (p_hash == PROMPT_GOLD_HASH)
    desc_final = descricao or f"Prompt {versao or 'custom'} (hash {p_hash})"
    cur.execute("""
        INSERT INTO prompt_catalogo (hash, versao, descricao, prompt_template, e_ouro, ativo)
        VALUES (%s, %s, %s, %s, %s, TRUE)
        ON CONFLICT (hash) DO UPDATE SET
            versao = COALESCE(EXCLUDED.versao, prompt_catalogo.versao),
            prompt_template = COALESCE(prompt_catalogo.prompt_template, EXCLUDED.prompt_template),
            e_ouro = (prompt_catalogo.e_ouro OR EXCLUDED.e_ouro);
    """, (p_hash, versao, desc_final, prompt_template, is_gold))

def buscar_prompt_por_hash(p_hash):
    """Carrega o template congelado diretamente do PostgreSQL pelo hash imutavel."""
    hash_limpo = str(p_hash or "").strip()
    if not hash_limpo:
        return None
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT hash, versao, descricao, prompt_template, e_ouro
                    FROM prompt_catalogo
                    WHERE hash = %s AND ativo = TRUE
                    LIMIT 1;
                """, (hash_limpo,))
                row = cur.fetchone()
        conn.close()
        if not row or not row[3]:
            return None
        return {
            "hash": row[0],
            "versao": row[1] or PROMPT_VERSION_PADRAO,
            "descricao": row[2],
            "prompt_template": row[3],
            "e_ouro": bool(row[4])
        }
    except Exception as e:
        print(f"Aviso ao carregar prompt '{hash_limpo}' do catalogo: {e}")
        return None

def registrar_historico_combinacao(cur, caso_ref, seed_val, p_hash, res_norm, acao, classificacao_nova, ativa_nova, origem, motivo):
    cur.execute("""
        INSERT INTO combinacao_catalogo_historico (
            caso_referencia, seed, prompt_hash, resolution,
            acao, classificacao_nova, ativa_nova, origem, motivo
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s);
    """, (caso_ref or "", seed_val, p_hash, res_norm, acao, classificacao_nova, ativa_nova, origem, motivo or ""))

def buscar_melhor_combinacao_caso(caso_referencia):
    """Selecionador inteligente: busca combinacao OURO/PREMIUM/OBSERVACAO ativa para o caso clinico."""
    caso_limpo = normalizar_caso_referencia(caso_referencia)
    if not caso_limpo:
        return None
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        cc.caso_referencia,
                        cc.seed,
                        cc.prompt_hash,
                        cc.resolution,
                        cc.classificacao,
                        pc.versao,
                        pc.prompt_template
                    FROM combinacao_catalogo cc
                    LEFT JOIN prompt_catalogo pc ON pc.hash = cc.prompt_hash
                    WHERE cc.ativa = TRUE
                      AND cc.classificacao IN ('OURO', 'PREMIUM', 'OBSERVACAO')
                      AND cc.caso_referencia IN (%s, '')
                    ORDER BY
                        CASE WHEN cc.caso_referencia = %s THEN 0 ELSE 1 END ASC,
                        CASE cc.classificacao
                            WHEN 'OURO' THEN 1
                            WHEN 'PREMIUM' THEN 2
                            WHEN 'OBSERVACAO' THEN 3
                            ELSE 9
                        END ASC,
                        cc.atualizado_em DESC
                    LIMIT 1;
                """, (caso_limpo, caso_limpo))
                row = cur.fetchone()
        conn.close()
        if not row:
            return None
        return {
            "caso_referencia": row[0] or None,
            "seed": int(row[1]),
            "prompt_hash": row[2],
            "resolution": row[3],
            "classificacao": row[4],
            "prompt_version": row[5] or PROMPT_VERSION_PADRAO,
            "prompt_template": row[6]
        }
    except Exception as e:
        print(f"Aviso ao consultar combinacao_catalogo para caso '{caso_limpo}': {e}")
        return None

def carregar_catalogo_seeds_db():
    """Le seeds ativas e bloqueadas do PostgreSQL com cache em memoria de 5 minutos."""
    agora = time.time()
    if (
        CACHE_SEEDS["ativas"] is not None
        and CACHE_SEEDS["bloqueadas"] is not None
        and (agora - CACHE_SEEDS["timestamp"]) < CACHE_SEEDS_TTL
    ):
        return CACHE_SEEDS["ativas"], CACHE_SEEDS["bloqueadas"]

    ativas = set(s for s in SEEDS_PREMIUM if isinstance(s, int) and s > 0)
    bloqueadas = set(SEEDS_BLOQUEADAS)
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT seed, ativa FROM seed_catalogo;")
                rows = cur.fetchall()
        conn.close()
        if rows:
            ativas_db = {int(r[0]) for r in rows if r[1]}
            bloqueadas_db = {int(r[0]) for r in rows if not r[1]}
            bloqueadas.update(bloqueadas_db)
            if ativas_db:
                ativas = ativas_db
    except Exception as e:
        print(f"Aviso ao ler seed_catalogo do banco (usando fallback local): {e}")

    ativas_list = [s for s in ativas if s not in bloqueadas]
    CACHE_SEEDS["ativas"] = ativas_list
    CACHE_SEEDS["bloqueadas"] = bloqueadas
    CACHE_SEEDS["timestamp"] = agora
    return ativas_list, bloqueadas

def sortear_seed_segura():
    pool_valido, bloqueadas = carregar_catalogo_seeds_db()
    if USAR_POOL_PREMIUM and pool_valido:
        return random.choice(pool_valido)
    while True:
        candidata = random.randint(100000, 999999)
        if candidata not in bloqueadas:
            return candidata

def obter_config_simulacao(selected_color, caso_referencia=None, seed_override=None, prompt_ver_override=None, prompt_hash_override=None, res_override=None):
    cor_norm = normalizar_cor_bl(selected_color)

    tem_override_manual = any(
        v is not None and str(v).strip() != ""
        for v in (seed_override, prompt_ver_override, prompt_hash_override, res_override)
    )

    comb_recomendada = None
    if not (LAB_MODE and tem_override_manual):
        comb_recomendada = buscar_melhor_combinacao_caso(caso_referencia)

    if comb_recomendada is not None:
        p_hash = comb_recomendada["prompt_hash"]
        prompt_cat = buscar_prompt_por_hash(p_hash)
        if prompt_cat and prompt_cat.get("prompt_template"):
            prompt_template = prompt_cat["prompt_template"]
            versao_efetiva = prompt_cat["versao"]
        elif comb_recomendada.get("prompt_template"):
            prompt_template = comb_recomendada["prompt_template"]
            versao_efetiva = comb_recomendada["prompt_version"]
        else:
            versao_efetiva = normalizar_prompt_version(comb_recomendada.get("prompt_version"))
            prompt_template = obter_template_por_versao(versao_efetiva)

        resolucao_efetiva = normalizar_resolucao(comb_recomendada.get("resolution"))
        seed_usada = int(comb_recomendada["seed"])
        origem_seed = f"COMBINACAO_{comb_recomendada['classificacao']}"
        prompt_text = renderizar_prompt(prompt_template, cor_norm)
        return cor_norm, prompt_text, prompt_template, p_hash, versao_efetiva, resolucao_efetiva, seed_usada, origem_seed

    # Modo Laboratorio: aceita prompt_hash congelado ou prompt_version
    if LAB_MODE and prompt_hash_override and str(prompt_hash_override).strip():
        prompt_cat = buscar_prompt_por_hash(prompt_hash_override)
        if prompt_cat and prompt_cat.get("prompt_template"):
            p_hash = prompt_cat["hash"]
            versao_efetiva = prompt_cat["versao"]
            prompt_template = prompt_cat["prompt_template"]
        else:
            versao_efetiva = normalizar_prompt_version(prompt_ver_override)
            prompt_template = obter_template_por_versao(versao_efetiva)
            p_hash = calcular_prompt_hash_template(prompt_template)
    else:
        versao_efetiva = normalizar_prompt_version(prompt_ver_override) if LAB_MODE else PROMPT_VERSION_PADRAO
        prompt_template = obter_template_por_versao(versao_efetiva)
        p_hash = calcular_prompt_hash_template(prompt_template)

    resolucao_efetiva = normalizar_resolucao(res_override) if LAB_MODE else RESOLUCAO_PADRAO
    prompt_text = renderizar_prompt(prompt_template, cor_norm)

    if LAB_MODE and seed_override is not None and str(seed_override).strip() != "":
        try:
            seed_usada = int(seed_override)
            origem_seed = "LAB_OVERRIDE"
        except (ValueError, TypeError):
            seed_usada = sortear_seed_segura()
            origem_seed = "POOL_PREMIUM_DB" if USAR_POOL_PREMIUM else "ALEATORIA_SEGURA"
    elif USAR_POOL_PREMIUM:
        seed_usada = sortear_seed_segura()
        origem_seed = "POOL_PREMIUM_DB"
    elif SEED_FIXA_TESTE is not None:
        seed_usada = int(SEED_FIXA_TESTE)
        origem_seed = "FIXA_TESTE"
    else:
        seed_usada = sortear_seed_segura()
        origem_seed = "ALEATORIA_SEGURA"

    return cor_norm, prompt_text, prompt_template, p_hash, versao_efetiva, resolucao_efetiva, seed_usada, origem_seed

# Tabela oficial Mercado Pago (Taxa base vendedora: 4.98% | Acrescimos parcelado comprador 2x a 10x)
TAXA_BASE_CARTAO = 0.0498
TABELA_JUROS_PARCELAS_MP = {
    1: 0.0000,
    2: 0.0964,
    3: 0.1123,
    4: 0.1136,
    5: 0.1431,
    6: 0.1432,
    7: 0.1672,
    8: 0.1673,
    9: 0.1969,
    10: 0.2065
}

def calcular_opcoes_cartao(valor_base_pix):
    valor_liquido_desejado = float(valor_base_pix)
    valor_base_cartao = round(valor_liquido_desejado / (1.0 - TAXA_BASE_CARTAO), 2)
    opcoes = []
    for parcelas in range(1, 11):
        taxa_mp = TABELA_JUROS_PARCELAS_MP.get(parcelas, 0.0)
        total_comprador = round(valor_base_cartao * (1.0 + taxa_mp), 2)
        valor_parcela = round(total_comprador / parcelas, 2)
        opcoes.append({
            "parcelas": parcelas,
            "valor_base_order": f"{valor_base_cartao:.2f}",
            "valor_parcela": valor_parcela,
            "total_comprador": total_comprador,
            "label": (
                f"1x de R$ {total_comprador:.2f} (a vista no cartao)"
                if parcelas == 1
                else f"{parcelas}x de R$ {valor_parcela:.2f} (Total R$ {total_comprador:.2f})"
            )
        })
    return valor_base_cartao, opcoes

def get_db_connection():
    return psycopg2.connect(DATABASE_URL, sslmode='require')

def init_db():
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    CREATE TABLE IF NOT EXISTS usuarios (
                        id SERIAL PRIMARY KEY,
                        api_key VARCHAR(100) UNIQUE NOT NULL,
                        nome VARCHAR(100),
                        email VARCHAR(100) UNIQUE NOT NULL,
                        cro VARCHAR(50),
                        creditos INTEGER DEFAULT 0,
                        senha VARCHAR(255),
                        tentativas_login INTEGER DEFAULT 0,
                        email_verificado BOOLEAN DEFAULT FALSE,
                        codigo_verificacao VARCHAR(6),
                        limite_dispositivos INTEGER DEFAULT 1,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("ALTER TABLE usuarios ALTER COLUMN senha TYPE VARCHAR(255);")
                cur.execute("ALTER TABLE usuarios ADD COLUMN IF NOT EXISTS email_verificado BOOLEAN DEFAULT FALSE;")
                cur.execute("ALTER TABLE usuarios ADD COLUMN IF NOT EXISTS codigo_verificacao VARCHAR(6);")
                cur.execute("ALTER TABLE usuarios ADD COLUMN IF NOT EXISTS limite_dispositivos INTEGER DEFAULT 1;")

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS dispositivos_ativos (
                        id SERIAL PRIMARY KEY,
                        email_dentista VARCHAR(100) NOT NULL,
                        device_id VARCHAR(255) NOT NULL,
                        ultima_atividade TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                        UNIQUE (email_dentista, device_id)
                    );
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS dispositivos_utilizados (
                        device_id VARCHAR(255) PRIMARY KEY,
                        primeiro_email VARCHAR(100),
                        registrado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("""
                    INSERT INTO dispositivos_utilizados (device_id, primeiro_email)
                    SELECT DISTINCT device_id, email_dentista
                    FROM dispositivos_ativos
                    WHERE device_id IS NOT NULL AND device_id <> ''
                    ON CONFLICT (device_id) DO NOTHING;
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS pedidos_mp (
                        id SERIAL PRIMARY KEY,
                        order_id VARCHAR(100) UNIQUE NOT NULL,
                        email_dentista VARCHAR(100) NOT NULL,
                        qtd_creditos INTEGER NOT NULL,
                        creditado BOOLEAN DEFAULT FALSE,
                        metodo_pagamento VARCHAR(30) DEFAULT 'pix',
                        valor_pago VARCHAR(20),
                        parcelas INTEGER DEFAULT 1,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("ALTER TABLE pedidos_mp ADD COLUMN IF NOT EXISTS metodo_pagamento VARCHAR(30) DEFAULT 'pix';")
                cur.execute("ALTER TABLE pedidos_mp ADD COLUMN IF NOT EXISTS valor_pago VARCHAR(20);")
                cur.execute("ALTER TABLE pedidos_mp ADD COLUMN IF NOT EXISTS parcelas INTEGER DEFAULT 1;")

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS webhook_eventos (
                        webhook_event_id VARCHAR(200) PRIMARY KEY,
                        evento_tipo VARCHAR(50),
                        recurso_id VARCHAR(100),
                        processado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS auditoria_admin (
                        id SERIAL PRIMARY KEY,
                        acao VARCHAR(60) NOT NULL,
                        alvo_usuario VARCHAR(120),
                        valor INTEGER,
                        detalhes TEXT,
                        ip VARCHAR(64),
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS caso_catalogo (
                        codigo VARCHAR(40) PRIMARY KEY,
                        titulo VARCHAR(120) NOT NULL,
                        categoria_clinica VARCHAR(50),
                        observacao TEXT,
                        ativo BOOLEAN DEFAULT TRUE,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                for cod_c, tit_c, cat_c, obs_c in CASOS_INICIAIS:
                    cur.execute("""
                        INSERT INTO caso_catalogo (codigo, titulo, categoria_clinica, observacao, ativo)
                        VALUES (%s, %s, %s, %s, TRUE)
                        ON CONFLICT (codigo) DO NOTHING;
                    """, (cod_c, tit_c, cat_c, obs_c))

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS prompt_catalogo (
                        id SERIAL PRIMARY KEY,
                        hash VARCHAR(32) UNIQUE NOT NULL,
                        versao VARCHAR(50),
                        descricao TEXT,
                        prompt_template TEXT,
                        e_ouro BOOLEAN DEFAULT FALSE,
                        ativo BOOLEAN DEFAULT TRUE,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("ALTER TABLE prompt_catalogo ADD COLUMN IF NOT EXISTS prompt_template TEXT;")

                prompts_seed = [
                    (
                        PROMPT_GOLD_HASH,
                        PROMPT_VERSION_PADRAO,
                        "Prompt Ouro #1 (fechamento de diastema e estabilidade v1.2)",
                        PROMPT_TEMPLATE_V1_2_GOLD,
                        True
                    ),
                    (
                        calcular_prompt_hash_template(PROMPT_TEMPLATE_V1_1),
                        "v1.1",
                        "Prompt intermediario v1.1 (fechamento suave de diastemas)",
                        PROMPT_TEMPLATE_V1_1,
                        False
                    ),
                    (
                        calcular_prompt_hash_template(PROMPT_TEMPLATE_V1_0),
                        "v1.0",
                        "Prompt curto v1.0 (preservacao facial direta)",
                        PROMPT_TEMPLATE_V1_0,
                        False
                    ),
                ]
                for p_h, p_v, p_desc, p_tpl, p_ouro in prompts_seed:
                    cur.execute("""
                        INSERT INTO prompt_catalogo (hash, versao, descricao, prompt_template, e_ouro, ativo)
                        VALUES (%s, %s, %s, %s, %s, TRUE)
                        ON CONFLICT (hash) DO UPDATE SET
                            versao = COALESCE(EXCLUDED.versao, prompt_catalogo.versao),
                            prompt_template = COALESCE(prompt_catalogo.prompt_template, EXCLUDED.prompt_template),
                            e_ouro = (prompt_catalogo.e_ouro OR EXCLUDED.e_ouro);
                    """, (p_h, p_v, p_desc, p_tpl, p_ouro))

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS combinacao_catalogo (
                        id SERIAL PRIMARY KEY,
                        caso_referencia VARCHAR(40) NOT NULL DEFAULT '',
                        seed BIGINT NOT NULL,
                        prompt_hash VARCHAR(32) NOT NULL,
                        resolution VARCHAR(16) NOT NULL DEFAULT '2 MP',
                        classificacao VARCHAR(20) NOT NULL DEFAULT 'OBSERVACAO',
                        observacao TEXT,
                        ativa BOOLEAN DEFAULT TRUE,
                        atualizado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                        UNIQUE (caso_referencia, seed, prompt_hash, resolution)
                    );
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS combinacao_catalogo_historico (
                        id SERIAL PRIMARY KEY,
                        caso_referencia VARCHAR(40),
                        seed BIGINT,
                        prompt_hash VARCHAR(32),
                        resolution VARCHAR(16),
                        acao VARCHAR(30) NOT NULL,
                        classificacao_nova VARCHAR(20) NOT NULL,
                        ativa_nova BOOLEAN NOT NULL,
                        origem VARCHAR(30) NOT NULL,
                        motivo TEXT,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("""
                    CREATE INDEX IF NOT EXISTS idx_comb_cat_lookup
                    ON combinacao_catalogo(caso_referencia, seed, prompt_hash, resolution);
                """)
                cur.execute("CREATE INDEX IF NOT EXISTS idx_comb_class ON combinacao_catalogo(classificacao);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_comb_ativa ON combinacao_catalogo(ativa);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_comb_hist_caso ON combinacao_catalogo_historico(caso_referencia, seed);")

                # Garante que a combinacao inicial DS-104 acompanhe a resolucao padrao de 2 MP
                cur.execute("""
                    UPDATE combinacao_catalogo
                    SET resolution = %s,
                        observacao = %s,
                        atualizado_em = CURRENT_TIMESTAMP
                    WHERE caso_referencia = 'DS-104'
                      AND seed = %s
                      AND prompt_hash = %s
                      AND resolution = '4 MP'
                      AND NOT EXISTS (
                          SELECT 1 FROM combinacao_catalogo c2
                          WHERE c2.caso_referencia = 'DS-104'
                            AND c2.seed = %s
                            AND c2.prompt_hash = %s
                            AND c2.resolution = %s
                      );
                """, (
                    RESOLUCAO_PADRAO,
                    "Combinacao ouro inicial: fechamento de diastema e estabilidade em 2 MP",
                    SEED_GOLD,
                    PROMPT_GOLD_HASH,
                    SEED_GOLD,
                    PROMPT_GOLD_HASH,
                    RESOLUCAO_PADRAO
                ))

                for caso_c, seed_c, hash_c, res_c, class_c, obs_c, ativa_c in COMBINACOES_INICIAIS:
                    cur.execute("""
                        INSERT INTO combinacao_catalogo (caso_referencia, seed, prompt_hash, resolution, classificacao, observacao, ativa)
                        VALUES (%s, %s, %s, %s, %s, %s, %s)
                        ON CONFLICT (caso_referencia, seed, prompt_hash, resolution) DO NOTHING;
                    """, (caso_c, seed_c, hash_c, res_c, class_c, obs_c, ativa_c))

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS simulacoes (
                        id SERIAL PRIMARY KEY,
                        email_dentista VARCHAR(100) NOT NULL,
                        caso_referencia VARCHAR(40),
                        seed_usada BIGINT NOT NULL,
                        origem_seed VARCHAR(40) NOT NULL,
                        cor VARCHAR(10) NOT NULL,
                        prompt_version VARCHAR(50) NOT NULL,
                        prompt_hash VARCHAR(32),
                        is_prompt_gold BOOLEAN DEFAULT FALSE,
                        resolution VARCHAR(16) DEFAULT '2 MP',
                        prediction_id VARCHAR(100),
                        tempo_segundos NUMERIC(6, 2),
                        raw_w INTEGER,
                        raw_h INTEGER,
                        arquivo_kb NUMERIC(8, 1),
                        nota_qualidade INTEGER,
                        resultado VARCHAR(20),
                        motivo_ruim VARCHAR(60),
                        classificada BOOLEAN DEFAULT FALSE,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS caso_referencia VARCHAR(40);")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS prompt_hash VARCHAR(32);")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS is_prompt_gold BOOLEAN DEFAULT FALSE;")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS resolution VARCHAR(16) DEFAULT '2 MP';")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS raw_w INTEGER;")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS raw_h INTEGER;")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS arquivo_kb NUMERIC(8, 1);")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS nota_qualidade INTEGER;")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS resultado VARCHAR(20);")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS motivo_ruim VARCHAR(60);")
                cur.execute("ALTER TABLE simulacoes ADD COLUMN IF NOT EXISTS classificada BOOLEAN DEFAULT FALSE;")

                cur.execute("UPDATE simulacoes SET is_prompt_gold = (prompt_hash = %s) WHERE prompt_hash IS NOT NULL;", (PROMPT_GOLD_HASH,))

                cur.execute("CREATE INDEX IF NOT EXISTS idx_sim_seed ON simulacoes(seed_usada);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_sim_resultado ON simulacoes(resultado);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_sim_matriz ON simulacoes(seed_usada, prompt_version, resolution);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_prompt_hash ON simulacoes(prompt_hash);")
                cur.execute("CREATE INDEX IF NOT EXISTS idx_sim_clinico ON simulacoes(caso_referencia, seed_usada, prompt_hash, resolution);")

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS seed_catalogo (
                        seed BIGINT PRIMARY KEY,
                        classificacao VARCHAR(20) NOT NULL,
                        observacao TEXT,
                        ativa BOOLEAN DEFAULT TRUE,
                        atualizado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("""
                    CREATE TABLE IF NOT EXISTS seed_catalogo_historico (
                        id SERIAL PRIMARY KEY,
                        seed BIGINT NOT NULL,
                        acao VARCHAR(30) NOT NULL,
                        classificacao_nova VARCHAR(20) NOT NULL,
                        ativa_nova BOOLEAN NOT NULL,
                        origem VARCHAR(30) NOT NULL,
                        motivo TEXT,
                        criado_em TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                """)

                cur.execute("CREATE INDEX IF NOT EXISTS idx_seed_hist_seed ON seed_catalogo_historico(seed);")

                for seed_val, classif, obs in SEEDS_PREMIUM_INICIAIS:
                    cur.execute("""
                        INSERT INTO seed_catalogo (seed, classificacao, observacao, ativa)
                        VALUES (%s, %s, %s, TRUE)
                        ON CONFLICT (seed) DO NOTHING;
                    """, (seed_val, classif, obs))

                for seed_val, classif, obs in SEEDS_BLOQUEADAS_INICIAIS:
                    cur.execute("""
                        INSERT INTO seed_catalogo (seed, classificacao, observacao, ativa)
                        VALUES (%s, %s, %s, FALSE)
                        ON CONFLICT (seed) DO NOTHING;
                    """, (seed_val, classif, obs))

        conn.close()
    except Exception as e:
        print(f"Erro ao inicializar o banco: {e}")

init_db()

print(f"Servidor iniciado com Flux 2 Pro ({RESOLUCAO_PADRAO} | {PROMPT_VERSION_PADRAO} | gold_hash={PROMPT_GOLD_HASH} | LAB_MODE={LAB_MODE} | COBRAR={LAB_COBRAR_CREDITOS}) + Mercado Pago")

def registrar_historico_seed(cur, seed_val, acao, classificacao_nova, ativa_nova, origem, motivo):
    cur.execute("""
        INSERT INTO seed_catalogo_historico (seed, acao, classificacao_nova, ativa_nova, origem, motivo)
        VALUES (%s, %s, %s, %s, %s, %s);
    """, (seed_val, acao, classificacao_nova, ativa_nova, origem, motivo or ""))

def enviar_email_codigo(destinatario, nome, codigo, assunto="Codigo de Verificacao - Dental Smile"):
    if not RESEND_API_KEY:
        print(f"[MODO TESTE SEM RESEND_API_KEY] Codigo para {destinatario}: {codigo}")
        return True

    saudacao = f"Ola, Dr(a). {nome}!" if nome else "Ola!"
    html_content = f"""
    <div style="font-family: Arial, sans-serif; max-width: 500px; margin: auto; padding: 20px; border: 1px solid #e0e0e0; border-radius: 10px;">
        <h2 style="color: #5C6BC0; text-align: center;">Dental Smile</h2>
        <p>{saudacao}</p>
        <p>Use o codigo de 6 digitos abaixo para validar seu acesso:</p>
        <div style="background-color: #f4f6f9; padding: 15px; text-align: center; border-radius: 8px; margin: 20px 0;">
            <span style="font-size: 28px; font-weight: bold; letter-spacing: 6px; color: #333;">{codigo}</span>
        </div>
        <p style="font-size: 12px; color: #777;">Se voce nao solicitou este codigo, apenas ignore este e-mail.</p>
        <hr style="border: none; border-top: 1px solid #eee; margin: 20px 0;">
        <p style="font-size: 11px; color: #999; text-align: center;">Dental Smile &bull; <a href="https://dentalsmile.ia.br" style="color: #5C6BC0; text-decoration: none;">dentalsmile.ia.br</a></p>
    </div>
    """

    try:
        resp = requests.post(
            "https://api.resend.com/emails",
            headers={
                "Authorization": f"Bearer {RESEND_API_KEY}",
                "Content-Type": "application/json"
            },
            json={
                "from": "Dental Smile <contato@dentalsmile.ia.br>",
                "to": [destinatario],
                "subject": assunto,
                "html": html_content
            },
            timeout=15
        )
        return resp.status_code in [200, 201]
    except Exception as e:
        print(f"Erro ao enviar e-mail: {e}")
        return False

def validar_limite_dispositivo(cur, email, device_id, limite):
    if not device_id:
        return True, "OK"

    if device_id not in ('unknown_device', 'unknown_ios'):
        cur.execute("""
            INSERT INTO dispositivos_utilizados (device_id, primeiro_email)
            VALUES (%s, %s)
            ON CONFLICT (device_id) DO NOTHING;
        """, (device_id, email))

    cur.execute("SELECT id FROM dispositivos_ativos WHERE email_dentista = %s AND device_id = %s;", (email, device_id))
    if cur.fetchone():
        cur.execute("UPDATE dispositivos_ativos SET ultima_atividade = CURRENT_TIMESTAMP WHERE email_dentista = %s AND device_id = %s;", (email, device_id))
        return True, "OK"

    cur.execute("SELECT COUNT(*) FROM dispositivos_ativos WHERE email_dentista = %s;", (email,))
    qtd_ativos = cur.fetchone()[0]

    if qtd_ativos >= limite:
        return False, f"Limite de {limite} dispositivo(s) simultaneo(s) atingido para o seu plano."

    cur.execute("INSERT INTO dispositivos_ativos (email_dentista, device_id) VALUES (%s, %s);", (email, device_id))
    return True, "OK"

def creditar_usuario_por_email(email_dentista, qtd_creditos):
    if not email_dentista or qtd_creditos <= 0:
        return None

    email_limpo = email_dentista.strip().lower()
    novo_limite = 1
    if qtd_creditos >= 100:
        novo_limite = 3
    elif qtd_creditos >= 30:
        novo_limite = 2

    conn = get_db_connection()
    with conn:
        with conn.cursor() as cur:
            cur.execute("""
                UPDATE usuarios
                SET creditos = creditos + %s,
                    limite_dispositivos = GREATEST(COALESCE(limite_dispositivos, 1), %s)
                WHERE email = %s OR api_key = %s
                RETURNING creditos, limite_dispositivos;
            """, (qtd_creditos, novo_limite, email_limpo, email_limpo))
            res = cur.fetchone()
    conn.close()
    return res

def obter_dados_pagador(email, cpf_pagador, incluir_nome=True, email_override=None):
    email_payer = (email_override or email or "").strip().lower()
    cpf_limpo = "".join(filter(str.isdigit, cpf_pagador or ""))
    if len(cpf_limpo) != 11:
        cpf_limpo = "19119119100"

    payer = {
        "email": email_payer,
        "identification": {
            "type": "CPF",
            "number": cpf_limpo
        }
    }

    if incluir_nome:
        primeiro_nome = "APRO"
        sobrenome = "Dentista"
        try:
            conn = get_db_connection()
            with conn:
                with conn.cursor() as cur:
                    cur.execute("SELECT nome FROM usuarios WHERE email = %s OR api_key = %s;", (email, email))
                    user_row = cur.fetchone()
                    if user_row and user_row[0] and user_row[0].strip():
                        partes_nome = user_row[0].strip().split(" ", 1)
                        primeiro_nome = partes_nome[0]
                        sobrenome = partes_nome[1] if len(partes_nome) > 1 else "Silva"
            conn.close()
        except Exception as db_err:
            print(f"Aviso ao consultar nome do pagador: {db_err}")

        payer["first_name"] = primeiro_nome
        payer["last_name"] = sobrenome

    return payer

def calcular_mp(width, height):
    return round((float(width) * float(height)) / 1_000_000.0, 2)

def calcular_confianca_amostra(total_avaliadas):
    if total_avaliadas < MIN_AVALIACOES_DECISAO:
        return "BAIXA"
    if total_avaliadas < 20:
        return "MEDIA"
    return "ALTA"

def calcular_score_ponderado(media, total_avaliadas):
    """Media Bayesiana: pondera nota media pelo volume de avaliacoes."""
    if media is None or total_avaliadas <= 0:
        return None
    v = float(total_avaliadas)
    m = float(MIN_AVALIACOES_DECISAO)
    score = ((v * float(media)) + (m * MEDIA_PRIOR_BAYESIANA)) / (v + m)
    return round(score, 3)

@app.route('/gerenciar-caso', methods=['POST'])
@exigir_admin
def gerenciar_caso():
    """Cadastra ou atualiza um caso clinico padronizado no caso_catalogo."""
    data = request.get_json(force=True, silent=True) or {}
    codigo = normalizar_caso_referencia(data.get('codigo') or data.get('caso_referencia'))
    titulo = str(data.get('titulo') or '').strip()[:120]
    categoria = str(data.get('categoria_clinica') or '').strip().upper()[:50] or None
    observacao = str(data.get('observacao') or '').strip()
    ativo = bool(data.get('ativo', True))

    if not codigo or not titulo:
        return jsonify({"success": False, "error": "Informe codigo e titulo do caso clinico."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO caso_catalogo (codigo, titulo, categoria_clinica, observacao, ativo)
                    VALUES (%s, %s, %s, %s, %s)
                    ON CONFLICT (codigo) DO UPDATE SET
                        titulo = EXCLUDED.titulo,
                        categoria_clinica = COALESCE(EXCLUDED.categoria_clinica, caso_catalogo.categoria_clinica),
                        observacao = EXCLUDED.observacao,
                        ativo = EXCLUDED.ativo;
                """, (codigo, titulo, categoria, observacao, ativo))
        conn.close()
        registrar_auditoria_admin("GERENCIAR_CASO", codigo, int(ativo), f"{titulo} ({categoria or 'GERAL'})")
        return jsonify({
            "success": True,
            "codigo": codigo,
            "titulo": titulo,
            "categoria_clinica": categoria,
            "ativo": ativo
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/casos-catalogo', methods=['GET'])
@exigir_admin
def casos_catalogo():
    """Lista casos clinicos padronizados."""
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT codigo, titulo, categoria_clinica, observacao, ativo, criado_em
                    FROM caso_catalogo
                    ORDER BY codigo ASC;
                """)
                rows = cur.fetchall()
        conn.close()
        itens = [
            {
                "codigo": r[0],
                "titulo": r[1],
                "categoria_clinica": r[2],
                "observacao": r[3],
                "ativo": bool(r[4]),
                "criado_em": r[5].isoformat() if r[5] else None
            }
            for r in rows
        ]
        return jsonify({"success": True, "total": len(itens), "casos": itens}), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/gerenciar-combinacao', methods=['POST'])
@exigir_admin
def gerenciar_combinacao():
    """Registra ou atualiza uma combinacao (caso_referencia + seed + prompt_hash + resolution) com historico."""
    data = request.get_json(force=True, silent=True) or {}
    caso_ref = normalizar_caso_referencia(data.get('caso_referencia') or data.get('caso_clinico'))
    p_hash = str(data.get('prompt_hash') or '').strip()
    res_norm = normalizar_resolucao(data.get('resolution'))
    classificacao = str(data.get('classificacao') or 'OURO').strip().upper()
    observacao = str(data.get('observacao') or '').strip()
    ativa = bool(data.get('ativa', classificacao != 'BLOQUEADA'))
    acao_hist = "BLOQUEADA" if not ativa or classificacao == "BLOQUEADA" else f"CLASSIFICADA_{classificacao}"

    try:
        seed_val = int(data.get('seed'))
    except (ValueError, TypeError):
        return jsonify({"success": False, "error": "Seed invalida."}), 400

    if not p_hash:
        return jsonify({"success": False, "error": "prompt_hash e obrigatorio."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO combinacao_catalogo (
                        caso_referencia, seed, prompt_hash, resolution,
                        classificacao, observacao, ativa, atualizado_em
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, CURRENT_TIMESTAMP)
                    ON CONFLICT (caso_referencia, seed, prompt_hash, resolution) DO UPDATE SET
                        classificacao = EXCLUDED.classificacao,
                        observacao = EXCLUDED.observacao,
                        ativa = EXCLUDED.ativa,
                        atualizado_em = CURRENT_TIMESTAMP;
                """, (caso_ref, seed_val, p_hash, res_norm, classificacao, observacao, ativa))

                registrar_historico_combinacao(
                    cur, caso_ref, seed_val, p_hash, res_norm,
                    acao_hist, classificacao, ativa,
                    "MANUAL_API", observacao or f"Atualizado via /gerenciar-combinacao para {classificacao}"
                )
        conn.close()
        registrar_auditoria_admin(
            "GERENCIAR_COMBINACAO",
            f"{caso_ref or 'GERAL'}:{seed_val}:{p_hash}:{res_norm}",
            int(ativa),
            f"{classificacao}: {observacao}"
        )
        return jsonify({
            "success": True,
            "caso_referencia": caso_ref or None,
            "seed": seed_val,
            "prompt_hash": p_hash,
            "resolution": res_norm,
            "classificacao": classificacao,
            "ativa": ativa
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/auto-promover-combinacoes', methods=['POST'])
@exigir_admin
def auto_promover_combinacoes():
    """Promove para PREMIUM ou bloqueia combinacoes (caso + seed + prompt_hash + resolution) automaticamente."""
    data = request.get_json(force=True, silent=True) or {}
    min_aval_promocao = int(data.get('min_avaliacoes_promocao', MIN_AVALIACOES_AUTO_PROMOCAO))
    min_aval_bloqueio = int(data.get('min_avaliacoes_bloqueio', MIN_AVALIACOES_DECISAO))

    promovidas = []
    bloqueadas = []

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        COALESCE(s.caso_referencia, '') AS caso_ref,
                        s.seed_usada,
                        COALESCE(s.prompt_hash, '') AS p_hash,
                        COALESCE(s.resolution, '2 MP') AS res_norm,
                        COUNT(*) FILTER (WHERE s.classificada = TRUE) AS total_avaliadas,
                        ROUND(AVG(s.nota_qualidade)::numeric, 2) AS media_nota,
                        COUNT(*) FILTER (WHERE s.resultado = 'RUIM') AS qtd_ruim,
                        cc.classificacao AS status_catalogo
                    FROM simulacoes s
                    LEFT JOIN combinacao_catalogo cc
                           ON COALESCE(cc.caso_referencia, '') = COALESCE(s.caso_referencia, '')
                          AND cc.seed = s.seed_usada
                          AND COALESCE(cc.prompt_hash, '') = COALESCE(s.prompt_hash, '')
                          AND COALESCE(cc.resolution, '2 MP') = COALESCE(s.resolution, '2 MP')
                    WHERE s.prompt_hash IS NOT NULL AND s.prompt_hash <> ''
                    GROUP BY
                        COALESCE(s.caso_referencia, ''),
                        s.seed_usada,
                        COALESCE(s.prompt_hash, ''),
                        COALESCE(s.resolution, '2 MP'),
                        cc.classificacao;
                """)
                rows = cur.fetchall()

                for r in rows:
                    caso_ref = normalizar_caso_referencia(r[0])
                    seed_num = int(r[1])
                    p_hash = r[2]
                    res_norm = r[3]
                    total_aval = int(r[4])
                    media = float(r[5]) if r[5] is not None else None
                    qtd_ruim = int(r[6])
                    status_cat = r[7] or "NAO_CATALOGADA"

                    if media is None or status_cat == "OURO":
                        continue

                    if total_aval >= min_aval_promocao and media >= 4.5 and qtd_ruim == 0 and status_cat != "PREMIUM":
                        obs = f"Auto-promovida: media {media:.2f} em {total_aval} avaliacoes (0 ruins)"
                        cur.execute("""
                            INSERT INTO combinacao_catalogo (
                                caso_referencia, seed, prompt_hash, resolution,
                                classificacao, observacao, ativa, atualizado_em
                            )
                            VALUES (%s, %s, %s, %s, 'PREMIUM', %s, TRUE, CURRENT_TIMESTAMP)
                            ON CONFLICT (caso_referencia, seed, prompt_hash, resolution) DO UPDATE SET
                                classificacao = 'PREMIUM',
                                observacao = EXCLUDED.observacao,
                                ativa = TRUE,
                                atualizado_em = CURRENT_TIMESTAMP;
                        """, (caso_ref, seed_num, p_hash, res_norm, obs))

                        registrar_historico_combinacao(
                            cur, caso_ref, seed_num, p_hash, res_norm,
                            "PROMOVIDA_AUTO", "PREMIUM", True,
                            "AUTO_PROMOVER", obs
                        )
                        promovidas.append({
                            "caso_referencia": caso_ref or None,
                            "seed": seed_num,
                            "prompt_hash": p_hash,
                            "resolution": res_norm,
                            "media": media,
                            "avaliadas": total_aval
                        })

                    elif (
                        (total_aval >= min_aval_bloqueio and (media < 3.0 or qtd_ruim >= 2))
                        or (qtd_ruim >= 2 and media <= 1.5)
                    ) and status_cat != "BLOQUEADA":
                        obs = f"Auto-bloqueada: media {media:.2f} em {total_aval} avaliacoes ({qtd_ruim} ruins)"
                        cur.execute("""
                            INSERT INTO combinacao_catalogo (
                                caso_referencia, seed, prompt_hash, resolution,
                                classificacao, observacao, ativa, atualizado_em
                            )
                            VALUES (%s, %s, %s, %s, 'BLOQUEADA', %s, FALSE, CURRENT_TIMESTAMP)
                            ON CONFLICT (caso_referencia, seed, prompt_hash, resolution) DO UPDATE SET
                                classificacao = 'BLOQUEADA',
                                observacao = EXCLUDED.observacao,
                                ativa = FALSE,
                                atualizado_em = CURRENT_TIMESTAMP;
                        """, (caso_ref, seed_num, p_hash, res_norm, obs))

                        registrar_historico_combinacao(
                            cur, caso_ref, seed_num, p_hash, res_norm,
                            "BLOQUEADA_AUTO", "BLOQUEADA", False,
                            "AUTO_PROMOVER", obs
                        )
                        bloqueadas.append({
                            "caso_referencia": caso_ref or None,
                            "seed": seed_num,
                            "prompt_hash": p_hash,
                            "resolution": res_norm,
                            "media": media,
                            "avaliadas": total_aval,
                            "ruins": qtd_ruim
                        })
        conn.close()

        if promovidas or bloqueadas:
            registrar_auditoria_admin(
                "AUTO_PROMOVER_COMBINACOES",
                None,
                len(promovidas) + len(bloqueadas),
                f"promovidas={len(promovidas)}, bloqueadas={len(bloqueadas)}"
            )

        return jsonify({
            "success": True,
            "promovidas": promovidas,
            "bloqueadas": bloqueadas
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/combinacoes-catalogo', methods=['GET'])
@exigir_admin
def combinacoes_catalogo():
    """Lista combinacoes catalogadas (OURO, PREMIUM, OBSERVACAO, BLOQUEADA)."""
    caso_filtro = normalizar_caso_referencia(request.args.get("caso_referencia", ""))
    classif_filtro = str(request.args.get("classificacao", "")).strip().upper()
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                query = """
                    SELECT
                        cc.id,
                        cc.caso_referencia,
                        cc.seed,
                        cc.prompt_hash,
                        pc.versao AS prompt_versao_label,
                        pc.descricao AS prompt_descricao,
                        (pc.prompt_template IS NOT NULL) AS prompt_congelado,
                        cc.resolution,
                        cc.classificacao,
                        cc.observacao,
                        cc.ativa,
                        cc.atualizado_em
                    FROM combinacao_catalogo cc
                    LEFT JOIN prompt_catalogo pc ON pc.hash = cc.prompt_hash
                    WHERE 1=1
                """
                params = []
                if caso_filtro:
                    query += " AND cc.caso_referencia = %s "
                    params.append(caso_filtro)
                if classif_filtro:
                    query += " AND cc.classificacao = %s "
                    params.append(classif_filtro)

                query += " ORDER BY cc.atualizado_em DESC, cc.id DESC;"
                cur.execute(query, params)
                rows = cur.fetchall()
        conn.close()

        itens = [
            {
                "id": int(r[0]),
                "caso_referencia": r[1] or None,
                "seed": int(r[2]),
                "prompt_hash": r[3],
                "prompt_versao_label": r[4],
                "prompt_descricao": r[5],
                "prompt_congelado": bool(r[6]),
                "resolution": r[7],
                "classificacao": r[8],
                "observacao": r[9],
                "ativa": bool(r[10]),
                "atualizado_em": r[11].isoformat() if r[11] else None
            }
            for r in rows
        ]

        return jsonify({
            "success": True,
            "total": len(itens),
            "combinacoes": itens
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/ranking-combinacoes', methods=['GET'])
@exigir_admin
def ranking_combinacoes():
    """Retorna ranking por identidade da combinacao (caso_referencia + seed_usada + prompt_hash + resolution)."""
    caso_filtro = normalizar_caso_referencia(request.args.get("caso_referencia", ""))
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                query = """
                    SELECT
                        s.caso_referencia,
                        s.seed_usada,
                        s.prompt_hash,
                        BOOL_OR(s.is_prompt_gold OR (s.prompt_hash = %s)) AS is_prompt_gold,
                        s.resolution,
                        MAX(pc.versao) AS prompt_versao_label,
                        MAX(pc.descricao) AS prompt_descricao,
                        MAX(cc.classificacao) AS classificacao_catalogo,
                        BOOL_OR(cc.ativa) AS ativa_catalogo,
                        COUNT(*) AS total_simulacoes,
                        COUNT(*) FILTER (WHERE s.classificada = TRUE) AS total_avaliadas,
                        ROUND(AVG(s.nota_qualidade)::numeric, 2) AS media_nota,
                        COUNT(*) FILTER (WHERE s.resultado = 'EXCELENTE') AS qtd_excelente,
                        COUNT(*) FILTER (WHERE s.resultado = 'RUIM') AS qtd_ruim,
                        ROUND(AVG(s.tempo_segundos)::numeric, 2) AS tempo_medio_segundos,
                        (
                            SELECT m.motivo_ruim
                            FROM simulacoes m
                            WHERE COALESCE(m.caso_referencia, '') = COALESCE(s.caso_referencia, '')
                              AND m.seed_usada = s.seed_usada
                              AND COALESCE(m.prompt_hash, '') = COALESCE(s.prompt_hash, '')
                              AND COALESCE(m.resolution, '') = COALESCE(s.resolution, '')
                              AND m.motivo_ruim IS NOT NULL
                              AND m.motivo_ruim <> ''
                            GROUP BY m.motivo_ruim
                            ORDER BY COUNT(*) DESC
                            LIMIT 1
                        ) AS principal_motivo_ruim
                    FROM simulacoes s
                    LEFT JOIN prompt_catalogo pc ON pc.hash = s.prompt_hash
                    LEFT JOIN combinacao_catalogo cc
                           ON COALESCE(cc.caso_referencia, '') = COALESCE(s.caso_referencia, '')
                          AND cc.seed = s.seed_usada
                          AND COALESCE(cc.prompt_hash, '') = COALESCE(s.prompt_hash, '')
                          AND COALESCE(cc.resolution, '') = COALESCE(s.resolution, '')
                """
                params = [PROMPT_GOLD_HASH]
                if caso_filtro:
                    query += " WHERE s.caso_referencia = %s "
                    params.append(caso_filtro)

                query += """
                    GROUP BY
                        s.caso_referencia,
                        s.seed_usada,
                        s.prompt_hash,
                        s.resolution;
                """
                cur.execute(query, params)
                rows = cur.fetchall()
        conn.close()

        combinacoes = []
        for r in rows:
            total_sim = int(r[9])
            total_aval = int(r[10])
            media = float(r[11]) if r[11] is not None else None
            score_pond = calcular_score_ponderado(media, total_aval)
            combinacoes.append({
                "caso_referencia": r[0],
                "seed": int(r[1]),
                "prompt_hash": r[2],
                "is_prompt_gold": bool(r[3]),
                "resolution": r[4],
                "prompt_versao_label": r[5],
                "prompt_descricao": r[6],
                "classificacao_catalogo": r[7] or "NAO_CATALOGADA",
                "ativa_catalogo": r[8],
                "simulacoes": total_sim,
                "avaliadas": total_aval,
                "confianca": calcular_confianca_amostra(total_aval),
                "media": media,
                "score_ponderado": score_pond,
                "excelentes": int(r[12]),
                "ruins": int(r[13]),
                "tempo_medio_segundos": float(r[14]) if r[14] is not None else None,
                "principal_motivo_ruim": r[15]
            })

        combinacoes.sort(
            key=lambda x: (
                x["score_ponderado"] is not None,
                x["score_ponderado"] if x["score_ponderado"] is not None else -1.0,
                x["avaliadas"],
                x["simulacoes"]
            ),
            reverse=True
        )

        return jsonify({
            "success": True,
            "total": len(combinacoes),
            "combinacoes": combinacoes
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/lab-matriz', methods=['GET'])
@exigir_admin
def lab_matriz():
    """Lista execucoes agrupadas por (seed_usada, prompt_version, prompt_hash, resolution) para testes controlados."""
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        id,
                        caso_referencia,
                        seed_usada,
                        origem_seed,
                        prompt_version,
                        prompt_hash,
                        is_prompt_gold,
                        resolution,
                        cor,
                        tempo_segundos,
                        nota_qualidade,
                        resultado,
                        motivo_ruim,
                        criado_em
                    FROM simulacoes
                    ORDER BY id DESC
                    LIMIT 50;
                """)
                rows = cur.fetchall()
        conn.close()

        itens = [
            {
                "simulacao_id": int(r[0]),
                "caso_referencia": r[1],
                "seed": int(r[2]),
                "origem_seed": r[3],
                "prompt_version": r[4],
                "prompt_hash": r[5],
                "is_prompt_gold": bool(r[6]) if r[6] is not None else (r[5] == PROMPT_GOLD_HASH),
                "resolution": r[7],
                "cor": r[8],
                "tempo_segundos": float(r[9]) if r[9] is not None else None,
                "nota_qualidade": r[10],
                "resultado": r[11],
                "motivo_ruim": r[12],
                "criado_em": r[13].isoformat() if r[13] else None
            }
            for r in rows
        ]

        return jsonify({
            "success": True,
            "lab_mode": LAB_MODE,
            "lab_cobra_creditos": LAB_COBRAR_CREDITOS,
            "prompt_gold_hash": PROMPT_GOLD_HASH,
            "total": len(itens),
            "execucoes": itens
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/gerenciar-seed', methods=['POST'])
@exigir_admin
def gerenciar_seed():
    """Promove, atualiza ou bloqueia uma seed no PostgreSQL, grava historico e invalida o cache."""
    data = request.get_json(force=True, silent=True) or {}
    try:
        seed_val = int(data.get('seed'))
    except (ValueError, TypeError):
        return jsonify({"success": False, "error": "Seed invalida."}), 400

    classificacao = str(data.get('classificacao', 'PREMIUM')).strip().upper()
    observacao = str(data.get('observacao', '')).strip()
    ativa = bool(data.get('ativa', classificacao != 'BLOQUEADA'))
    acao_hist = "BLOQUEADA" if not ativa or classificacao == "BLOQUEADA" else f"CLASSIFICADA_{classificacao}"

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO seed_catalogo (seed, classificacao, observacao, ativa, atualizado_em)
                    VALUES (%s, %s, %s, %s, CURRENT_TIMESTAMP)
                    ON CONFLICT (seed) DO UPDATE SET
                        classificacao = EXCLUDED.classificacao,
                        observacao = EXCLUDED.observacao,
                        ativa = EXCLUDED.ativa,
                        atualizado_em = CURRENT_TIMESTAMP;
                """, (seed_val, classificacao, observacao, ativa))

                registrar_historico_seed(
                    cur, seed_val, acao_hist, classificacao, ativa,
                    "MANUAL_API", observacao or f"Atualizado via /gerenciar-seed para {classificacao}"
                )
        conn.close()
        invalidar_cache_seeds()
        registrar_auditoria_admin("GERENCIAR_SEED", str(seed_val), int(ativa), f"{classificacao}: {observacao}")
        return jsonify({
            "success": True,
            "seed": seed_val,
            "classificacao": classificacao,
            "ativa": ativa
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/avaliar-simulacao', methods=['POST'])
@rate_limit("avaliar", limite=30, janela_segundos=60)
def avaliar_simulacao():
    """Registra nota (1 a 5), classificacao (EXCELENTE/BOA/MEDIA/RUIM) e motivo_ruim opcional."""
    data = request.get_json(force=True, silent=True) or {}
    simulacao_id = data.get('simulacao_id')
    prediction_id = str(data.get('prediction_id', '')).strip()
    nota_raw = data.get('nota_qualidade')
    resultado = str(data.get('resultado', '')).strip().upper()
    motivo_ruim = str(data.get('motivo_ruim', '')).strip().upper()

    if not simulacao_id and not prediction_id:
        return jsonify({"success": False, "error": "Informe simulacao_id ou prediction_id."}), 400

    nota = None
    if nota_raw is not None and str(nota_raw).strip() != "":
        try:
            nota = max(1, min(5, int(nota_raw)))
        except (ValueError, TypeError):
            return jsonify({"success": False, "error": "nota_qualidade deve ser um numero inteiro entre 1 e 5."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                if simulacao_id:
                    cur.execute("""
                        UPDATE simulacoes
                        SET nota_qualidade = %s,
                            resultado = %s,
                            motivo_ruim = %s,
                            classificada = TRUE
                        WHERE id = %s;
                    """, (nota, resultado or None, motivo_ruim or None, int(simulacao_id)))
                else:
                    cur.execute("""
                        UPDATE simulacoes
                        SET nota_qualidade = %s,
                            resultado = %s,
                            motivo_ruim = %s,
                            classificada = TRUE
                        WHERE prediction_id = %s;
                    """, (nota, resultado or None, motivo_ruim or None, prediction_id))
        conn.close()
        return jsonify({
            "success": True,
            "nota_qualidade": nota,
            "motivo_ruim": motivo_ruim or None
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/ranking-seeds', methods=['GET'])
@exigir_admin
def ranking_seeds():
    """Retorna ranking das seeds ordenado por score bayesiano ponderado, confianca, latencia e causa de falha."""
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        s.seed_usada,
                        COUNT(*) AS total_simulacoes,
                        COUNT(*) FILTER (WHERE s.classificada = TRUE) AS total_avaliadas,
                        ROUND(AVG(s.nota_qualidade)::numeric, 2) AS media_nota,
                        COUNT(*) FILTER (WHERE s.resultado = 'EXCELENTE') AS qtd_excelente,
                        COUNT(*) FILTER (WHERE s.resultado = 'RUIM') AS qtd_ruim,
                        ROUND(AVG(s.tempo_segundos)::numeric, 2) AS tempo_medio_segundos,
                        c.classificacao AS status_catalogo,
                        c.ativa AS ativa_catalogo,
                        (
                            SELECT m.motivo_ruim
                            FROM simulacoes m
                            WHERE m.seed_usada = s.seed_usada
                              AND m.motivo_ruim IS NOT NULL
                              AND m.motivo_ruim <> ''
                            GROUP BY m.motivo_ruim
                            ORDER BY COUNT(*) DESC
                            LIMIT 1
                        ) AS principal_motivo_ruim
                    FROM simulacoes s
                    LEFT JOIN seed_catalogo c ON c.seed = s.seed_usada
                    GROUP BY s.seed_usada, c.classificacao, c.ativa;
                """)
                rows = cur.fetchall()
        conn.close()

        ranking = []
        for r in rows:
            seed_num = int(r[0])
            total_sim = int(r[1])
            total_aval = int(r[2])
            media = float(r[3]) if r[3] is not None else None
            qtd_exc = int(r[4])
            qtd_ruim = int(r[5])
            tempo_medio = float(r[6]) if r[6] is not None else None
            status_cat = r[7] or "NAO_CATALOGADA"
            ativa_cat = r[8]
            principal_motivo = r[9]

            confianca = calcular_confianca_amostra(total_aval)
            score_pond = calcular_score_ponderado(media, total_aval)

            if media is None:
                sugestao = "COLETAR_AVALIACOES"
            elif qtd_ruim >= 2 and media <= 1.5 and status_cat != "BLOQUEADA":
                sugestao = "BLOQUEAR_ARTEFATO_RECORRENTE"
            elif total_aval < MIN_AVALIACOES_DECISAO:
                sugestao = f"COLETAR_MAIS_AVALIACOES ({total_aval}/{MIN_AVALIACOES_DECISAO})"
            elif media >= 4.5 and qtd_ruim == 0 and status_cat not in ("OURO", "PREMIUM"):
                sugestao = "PROMOVER_PARA_PREMIUM"
            elif (media < 3.0 or qtd_ruim >= 2) and status_cat != "BLOQUEADA":
                sugestao = "BLOQUEAR_OU_REBAIXAR"
            else:
                sugestao = "MANTER_STATUS_ATUAL"

            ranking.append({
                "seed": seed_num,
                "simulacoes": total_sim,
                "avaliadas": total_aval,
                "confianca": confianca,
                "media": media,
                "score_ponderado": score_pond,
                "tempo_medio_segundos": tempo_medio,
                "excelentes": qtd_exc,
                "ruins": qtd_ruim,
                "principal_motivo_ruim": principal_motivo,
                "status_catalogo": status_cat,
                "ativa": ativa_cat,
                "sugestao": sugestao
            })

        ranking.sort(
            key=lambda x: (
                x["score_ponderado"] is not None,
                x["score_ponderado"] if x["score_ponderado"] is not None else -1.0,
                x["avaliadas"],
                x["simulacoes"]
            ),
            reverse=True
        )

        return jsonify({
            "success": True,
            "min_avaliacoes_decisao": MIN_AVALIACOES_DECISAO,
            "ranking": ranking
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/auto-promover-seeds', methods=['POST'])
@exigir_admin
def auto_promover_seeds():
    """Promove e bloqueia seeds automaticamente com base em volume minimo, media e historico."""
    data = request.get_json(force=True, silent=True) or {}
    min_aval_promocao = int(data.get('min_avaliacoes_promocao', MIN_AVALIACOES_AUTO_PROMOCAO))
    min_aval_bloqueio = int(data.get('min_avaliacoes_bloqueio', MIN_AVALIACOES_DECISAO))

    promovidas = []
    bloqueadas = []

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        s.seed_usada,
                        COUNT(*) FILTER (WHERE s.classificada = TRUE) AS total_avaliadas,
                        ROUND(AVG(s.nota_qualidade)::numeric, 2) AS media_nota,
                        COUNT(*) FILTER (WHERE s.resultado = 'RUIM') AS qtd_ruim,
                        c.classificacao AS status_catalogo
                    FROM simulacoes s
                    LEFT JOIN seed_catalogo c ON c.seed = s.seed_usada
                    GROUP BY s.seed_usada, c.classificacao;
                """)
                rows = cur.fetchall()

                for r in rows:
                    seed_num = int(r[0])
                    total_aval = int(r[1])
                    media = float(r[2]) if r[2] is not None else None
                    qtd_ruim = int(r[3])
                    status_cat = r[4] or "NAO_CATALOGADA"

                    if media is None or status_cat == "OURO":
                        continue

                    if total_aval >= min_aval_promocao and media >= 4.5 and qtd_ruim == 0 and status_cat != "PREMIUM":
                        obs = f"Auto-promovida: media {media:.2f} em {total_aval} avaliacoes (0 ruins)"
                        cur.execute("""
                            INSERT INTO seed_catalogo (seed, classificacao, observacao, ativa, atualizado_em)
                            VALUES (%s, 'PREMIUM', %s, TRUE, CURRENT_TIMESTAMP)
                            ON CONFLICT (seed) DO UPDATE SET
                                classificacao = 'PREMIUM',
                                observacao = EXCLUDED.observacao,
                                ativa = TRUE,
                                atualizado_em = CURRENT_TIMESTAMP;
                        """, (seed_num, obs))
                        registrar_historico_seed(
                            cur, seed_num, "PROMOVIDA_AUTO", "PREMIUM", True,
                            "AUTO_PROMOVER", obs
                        )
                        promovidas.append({"seed": seed_num, "media": media, "avaliadas": total_aval})

                    elif (
                        (total_aval >= min_aval_bloqueio and (media < 3.0 or qtd_ruim >= 2))
                        or (qtd_ruim >= 2 and media <= 1.5)
                    ) and status_cat != "BLOQUEADA":
                        obs = f"Auto-bloqueada: media {media:.2f} em {total_aval} avaliacoes ({qtd_ruim} ruins)"
                        cur.execute("""
                            INSERT INTO seed_catalogo (seed, classificacao, observacao, ativa, atualizado_em)
                            VALUES (%s, 'BLOQUEADA', %s, FALSE, CURRENT_TIMESTAMP)
                            ON CONFLICT (seed) DO UPDATE SET
                                classificacao = 'BLOQUEADA',
                                observacao = EXCLUDED.observacao,
                                ativa = FALSE,
                                atualizado_em = CURRENT_TIMESTAMP;
                        """, (seed_num, obs))
                        registrar_historico_seed(
                            cur, seed_num, "BLOQUEADA_AUTO", "BLOQUEADA", False,
                            "AUTO_PROMOVER", obs
                        )
                        bloqueadas.append({"seed": seed_num, "media": media, "avaliadas": total_aval, "ruins": qtd_ruim})
        conn.close()

        if promovidas or bloqueadas:
            invalidar_cache_seeds()
            registrar_auditoria_admin(
                "AUTO_PROMOVER_SEEDS",
                None,
                len(promovidas) + len(bloqueadas),
                f"promovidas={len(promovidas)}, bloqueadas={len(bloqueadas)}"
            )

        return jsonify({
            "success": True,
            "promovidas": promovidas,
            "bloqueadas": bloqueadas
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/dashboard-curadoria', methods=['GET'])
@exigir_admin
def dashboard_curadoria():
    """Painel executivo consolidado do catalogo de seeds, combinacoes, qualidade, latencia e motivos de falha."""
    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT
                        COUNT(*) AS total_catalogadas,
                        COUNT(*) FILTER (WHERE classificacao = 'OURO') AS ouro,
                        COUNT(*) FILTER (WHERE classificacao = 'PREMIUM') AS premium,
                        COUNT(*) FILTER (WHERE classificacao = 'OBSERVACAO') AS observacao,
                        COUNT(*) FILTER (WHERE classificacao = 'BLOQUEADA' OR ativa = FALSE) AS bloqueadas
                    FROM seed_catalogo;
                """)
                cat_row = cur.fetchone()

                cur.execute("""
                    SELECT
                        COUNT(*) AS total_comb,
                        COUNT(*) FILTER (WHERE classificacao = 'OURO') AS comb_ouro,
                        COUNT(*) FILTER (WHERE classificacao = 'PREMIUM') AS comb_premium,
                        COUNT(*) FILTER (WHERE classificacao = 'BLOQUEADA' OR ativa = FALSE) AS comb_bloqueadas
                    FROM combinacao_catalogo;
                """)
                comb_row = cur.fetchone()

                cur.execute("""
                    SELECT
                        COUNT(*) AS total_simulacoes,
                        COUNT(*) FILTER (WHERE classificada = TRUE) AS total_avaliadas,
                        ROUND(AVG(nota_qualidade)::numeric, 2) AS media_global,
                        COUNT(*) FILTER (WHERE resultado = 'EXCELENTE') AS total_excelentes,
                        COUNT(*) FILTER (WHERE resultado = 'RUIM') AS total_ruins,
                        ROUND(AVG(tempo_segundos)::numeric, 2) AS tempo_medio_segundos
                    FROM simulacoes;
                """)
                sim_row = cur.fetchone()

                cur.execute("""
                    SELECT cor, COUNT(*) AS qtd, ROUND(AVG(nota_qualidade)::numeric, 2) AS media
                    FROM simulacoes
                    GROUP BY cor
                    ORDER BY qtd DESC;
                """)
                cores_rows = cur.fetchall()

                cur.execute("""
                    SELECT motivo_ruim, COUNT(*) AS qtd
                    FROM simulacoes
                    WHERE motivo_ruim IS NOT NULL AND motivo_ruim <> ''
                    GROUP BY motivo_ruim
                    ORDER BY qtd DESC
                    LIMIT 10;
                """)
                motivos_rows = cur.fetchall()

                cur.execute("""
                    SELECT
                        seed_usada,
                        COUNT(*) AS simulacoes,
                        ROUND(AVG(tempo_segundos)::numeric, 2) AS tempo_medio_segundos,
                        ROUND(AVG(nota_qualidade)::numeric, 2) AS media_nota
                    FROM simulacoes
                    WHERE tempo_segundos IS NOT NULL
                    GROUP BY seed_usada
                    ORDER BY tempo_medio_segundos ASC
                    LIMIT 10;
                """)
                tempo_rows = cur.fetchall()

                cur.execute("""
                    SELECT seed, acao, classificacao_nova, origem, motivo, criado_em
                    FROM seed_catalogo_historico
                    ORDER BY criado_em DESC
                    LIMIT 10;
                """)
                hist_rows = cur.fetchall()

                cur.execute("""
                    SELECT caso_referencia, seed, prompt_hash, resolution, acao, classificacao_nova, origem, motivo, criado_em
                    FROM combinacao_catalogo_historico
                    ORDER BY criado_em DESC
                    LIMIT 10;
                """)
                comb_hist_rows = cur.fetchall()

                cur.execute("""
                    SELECT acao, alvo_usuario, valor, detalhes, ip, criado_em
                    FROM auditoria_admin
                    ORDER BY criado_em DESC
                    LIMIT 10;
                """)
                aud_rows = cur.fetchall()
        conn.close()

        return jsonify({
            "success": True,
            "modo_producao_ativo": USAR_POOL_PREMIUM,
            "lab_mode": LAB_MODE,
            "lab_cobra_creditos": LAB_COBRAR_CREDITOS,
            "prompt_version": PROMPT_VERSION_PADRAO,
            "prompt_gold_hash": PROMPT_GOLD_HASH,
            "resolution": RESOLUCAO_PADRAO,
            "admin_protegido": bool(ADMIN_API_KEY),
            "seeds_catalogadas": int(cat_row[0] or 0),
            "ouro": int(cat_row[1] or 0),
            "premium": int(cat_row[2] or 0),
            "observacao": int(cat_row[3] or 0),
            "bloqueadas": int(cat_row[4] or 0),
            "combinacoes_catalogadas": int(comb_row[0] or 0),
            "combinacoes_ouro": int(comb_row[1] or 0),
            "combinacoes_premium": int(comb_row[2] or 0),
            "combinacoes_bloqueadas": int(comb_row[3] or 0),
            "total_simulacoes": int(sim_row[0] or 0),
            "total_avaliadas": int(sim_row[1] or 0),
            "media_global": float(sim_row[2]) if sim_row[2] is not None else None,
            "total_excelentes": int(sim_row[3] or 0),
            "total_ruins": int(sim_row[4] or 0),
            "tempo_medio_segundos": float(sim_row[5]) if sim_row[5] is not None else None,
            "tempo_medio_por_seed": [
                {
                    "seed": int(r[0]),
                    "simulacoes": int(r[1]),
                    "tempo_medio_segundos": float(r[2]) if r[2] is not None else None,
                    "media_nota": float(r[3]) if r[3] is not None else None
                }
                for r in tempo_rows
            ],
            "desempenho_por_cor": [
                {
                    "cor": r[0],
                    "simulacoes": int(r[1]),
                    "media": float(r[2]) if r[2] is not None else None
                }
                for r in cores_rows
            ],
            "principais_motivos_ruim": [
                {"motivo": r[0], "ocorrencias": int(r[1])}
                for r in motivos_rows
            ],
            "ultimas_alteracoes_catalogo": [
                {
                    "seed": int(r[0]),
                    "acao": r[1],
                    "classificacao": r[2],
                    "origem": r[3],
                    "motivo": r[4],
                    "data": r[5].isoformat() if r[5] else None
                }
                for r in hist_rows
            ],
            "ultimas_alteracoes_combinacoes": [
                {
                    "caso_referencia": r[0] or None,
                    "seed": int(r[1]),
                    "prompt_hash": r[2],
                    "resolution": r[3],
                    "acao": r[4],
                    "classificacao": r[5],
                    "origem": r[6],
                    "motivo": r[7],
                    "data": r[8].isoformat() if r[8] else None
                }
                for r in comb_hist_rows
            ],
            "ultimas_acoes_admin": [
                {
                    "acao": r[0],
                    "alvo": r[1],
                    "valor": r[2],
                    "detalhes": r[3],
                    "ip": r[4],
                    "data": r[5].isoformat() if r[5] else None
                }
                for r in aud_rows
            ]
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/register', methods=['POST'])
@rate_limit("register", limite=8, janela_segundos=300)
def register():
    data = request.get_json(force=True, silent=True) or {}
    nome = data.get('nome', '').strip()
    email = data.get('email', '').strip().lower()
    cro = data.get('cro', '').strip()
    senha = data.get('senha', '')

    if not email or not senha:
        return jsonify({"success": False, "error": "E-mail e senha sao obrigatorios."}), 400

    codigo_otp = f"{random.randint(100000, 999999)}"
    senha_hash = gerar_hash_senha(senha)

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT id, email_verificado FROM usuarios WHERE email = %s;", (email,))
                existente = cur.fetchone()

                if existente:
                    if existente[1]:
                        conn.close()
                        return jsonify({"success": False, "error": "Este e-mail ja esta cadastrado e ativo."}), 400
                    else:
                        cur.execute("""
                            UPDATE usuarios
                            SET nome = %s, cro = %s, senha = %s, codigo_verificacao = %s
                            WHERE email = %s;
                        """, (nome, cro, senha_hash, codigo_otp, email))
                else:
                    cur.execute("""
                        INSERT INTO usuarios (api_key, nome, email, cro, senha, creditos, email_verificado, codigo_verificacao, limite_dispositivos)
                        VALUES (%s, %s, %s, %s, %s, 0, FALSE, %s, 1);
                    """, (email, nome, email, cro, senha_hash, codigo_otp))
        conn.close()

        enviar_email_codigo(email, nome, codigo_otp, "Ative sua conta - Codigo Dental Smile")

        return jsonify({
            "success": True,
            "requer_verificacao": True,
            "message": "Codigo de 6 digitos enviado para o seu e-mail!"
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/verify-email', methods=['POST'])
@rate_limit("verify_email", limite=15, janela_segundos=300)
def verify_email():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('email', '').strip().lower()
    codigo = data.get('codigo', '').strip()
    device_id = data.get('device_id', '').strip()

    if not email or not codigo:
        return jsonify({"success": False, "error": "E-mail e codigo sao obrigatorios."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT id, codigo_verificacao, email_verificado, nome, limite_dispositivos FROM usuarios WHERE email = %s;", (email,))
                user = cur.fetchone()

                if not user:
                    conn.close()
                    return jsonify({"success": False, "error": "Usuario nao encontrado."}), 404

                user_id, codigo_salvo, ja_verificado, nome, limite_disp = user

                if ja_verificado:
                    conn.close()
                    return jsonify({"success": True, "message": "Conta ja verificada!"}), 200

                if codigo != codigo_salvo:
                    conn.close()
                    return jsonify({"success": False, "error": "Codigo incorreto. Verifique seu e-mail e tente novamente."}), 400

                aparelho_ja_usado = False
                if device_id and device_id not in ('unknown_device', 'unknown_ios'):
                    cur.execute("SELECT 1 FROM dispositivos_utilizados WHERE device_id = %s;", (device_id,))
                    aparelho_ja_usado = cur.fetchone() is not None

                creditos_liberados = 0 if aparelho_ja_usado else CREDITOS_INICIAIS_NOVO_APARELHO

                cur.execute("""
                    UPDATE usuarios
                    SET email_verificado = TRUE, codigo_verificacao = NULL, creditos = %s
                    WHERE id = %s;
                """, (creditos_liberados, user_id))

                if device_id:
                    validar_limite_dispositivo(cur, email, device_id, limite_disp or 1)
        conn.close()

        if creditos_liberados > 0:
            msg_retorno = f"E-mail confirmado! Seu {creditos_liberados} credito gratuito foi liberado."
        else:
            msg_retorno = "E-mail confirmado! Este aparelho ja utilizou o aplicativo anteriormente e nao recebe novo credito gratuito."

        return jsonify({
            "success": True,
            "api_key": email,
            "nome": nome,
            "creditos": creditos_liberados,
            "message": msg_retorno
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/login', methods=['POST'])
@rate_limit("login", limite=15, janela_segundos=60)
def login():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('email', '').strip().lower()
    senha = data.get('senha', '')
    device_id = data.get('device_id', '').strip()

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    SELECT id, senha, tentativas_login, creditos, nome, email_verificado, limite_dispositivos
                    FROM usuarios WHERE email = %s;
                """, (email,))
                user = cur.fetchone()

                if not user:
                    conn.close()
                    return jsonify({"success": False, "error": "E-mail nao encontrado."}), 404

                user_id, senha_corr, tentativas, creditos, nome, email_verificado, limite_disp = user
                tentativas = tentativas or 0
                limite_disp = limite_disp or 1

                if tentativas >= 4:
                    conn.close()
                    return jsonify({"success": False, "bloqueado": True, "error": "Conta bloqueada por excesso de tentativas. Use 'Esqueci minha senha'."}), 403

                senha_valida, precisa_migrar_hash = verificar_senha_segura(senha_corr, senha)
                if not senha_valida:
                    novas_tentativas = tentativas + 1
                    cur.execute("UPDATE usuarios SET tentativas_login = %s WHERE id = %s;", (novas_tentativas, user_id))
                    conn.close()
                    return jsonify({"success": False, "error": "Senha incorreta."}), 401

                if precisa_migrar_hash:
                    cur.execute("UPDATE usuarios SET senha = %s WHERE id = %s;", (gerar_hash_senha(senha), user_id))

                if not email_verificado:
                    novo_codigo = f"{random.randint(100000, 999999)}"
                    cur.execute("UPDATE usuarios SET codigo_verificacao = %s WHERE id = %s;", (novo_codigo, user_id))
                    conn.close()
                    enviar_email_codigo(email, nome, novo_codigo, "Ative sua conta - Codigo Dental Smile")
                    return jsonify({
                        "success": False,
                        "requer_verificacao": True,
                        "error": "E-mail ainda nao confirmado. Enviamos um novo codigo de 6 digitos para voce."
                    }), 403

                permitido, msg_disp = validar_limite_dispositivo(cur, email, device_id, limite_disp)
                if not permitido:
                    conn.close()
                    return jsonify({"success": False, "limite_dispositivos": True, "error": msg_disp}), 403

                cur.execute("UPDATE usuarios SET tentativas_login = 0 WHERE id = %s;", (user_id,))
        conn.close()
        return jsonify({
            "success": True,
            "api_key": email,
            "creditos": creditos,
            "nome": nome,
            "limite_dispositivos": limite_disp
        }), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/forgot-password', methods=['POST'])
@rate_limit("forgot_password", limite=6, janela_segundos=300)
def forgot_password():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('email', '').strip().lower()

    if not email:
        return jsonify({"success": False, "error": "Informe o e-mail cadastrado."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT id, nome FROM usuarios WHERE email = %s;", (email,))
                user = cur.fetchone()

                if not user:
                    conn.close()
                    return jsonify({"success": False, "error": "E-mail nao encontrado no sistema."}), 404

                user_id, nome = user
                codigo_recuperacao = f"{random.randint(100000, 999999)}"
                cur.execute("UPDATE usuarios SET codigo_verificacao = %s WHERE id = %s;", (codigo_recuperacao, user_id))
        conn.close()

        enviar_email_codigo(email, nome, codigo_recuperacao, "Recuperacao de Senha - Dental Smile")

        return jsonify({"success": True, "message": "Codigo de recuperacao enviado para o seu e-mail."}), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/reset-password', methods=['POST'])
@rate_limit("reset_password", limite=10, janela_segundos=300)
def reset_password():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('email', '').strip().lower()
    codigo = data.get('codigo', '').strip()
    nova_senha = data.get('nova_senha', '')

    if not email or not codigo or not nova_senha:
        return jsonify({"success": False, "error": "Preencha todos os campos."}), 400

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT id, codigo_verificacao FROM usuarios WHERE email = %s;", (email,))
                user = cur.fetchone()

                if not user or user[1] != codigo:
                    conn.close()
                    return jsonify({"success": False, "error": "Codigo invalido ou expirado."}), 400

                nova_senha_hash = gerar_hash_senha(nova_senha)
                cur.execute("""
                    UPDATE usuarios
                    SET senha = %s, codigo_verificacao = NULL, tentativas_login = 0, email_verificado = TRUE
                    WHERE id = %s;
                """, (nova_senha_hash, user[0]))
        conn.close()

        return jsonify({"success": True, "message": "Senha alterada com sucesso!"}), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/reset-devices', methods=['POST'])
@rate_limit("reset_devices", limite=6, janela_segundos=300)
def reset_devices():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('email', '').strip().lower()
    device_id_atual = data.get('device_id', '').strip()

    try:
        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("DELETE FROM dispositivos_ativos WHERE email_dentista = %s;", (email,))
                if device_id_atual:
                    cur.execute("INSERT INTO dispositivos_ativos (email_dentista, device_id) VALUES (%s, %s);", (email, device_id_atual))
                    if device_id_atual not in ('unknown_device', 'unknown_ios'):
                        cur.execute("""
                            INSERT INTO dispositivos_utilizados (device_id, primeiro_email)
                            VALUES (%s, %s)
                            ON CONFLICT (device_id) DO NOTHING;
                        """, (device_id_atual, email))
        conn.close()
        return jsonify({"success": True, "message": "Dispositivos antigos desconectados com sucesso."}), 200
    except Exception as e:
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/check-credits', methods=['POST'])
def check_credits():
    data = request.get_json(force=True, silent=True) or {}
    api_key = data.get('api_key', '').strip().lower()

    if not api_key:
        return jsonify({"success": True, "creditos": 0}), 200

    conn = get_db_connection()
    with conn:
        with conn.cursor() as cur:
            cur.execute("SELECT creditos, limite_dispositivos FROM usuarios WHERE api_key = %s OR email = %s;", (api_key, api_key))
            user = cur.fetchone()
    conn.close()
    creditos = user[0] if user else 0
    limite = user[1] if user else 1
    return jsonify({"success": True, "creditos": creditos, "limite_dispositivos": limite}), 200

@app.route('/add-credits', methods=['POST'])
@exigir_admin
def add_credits():
    data = request.get_json(force=True, silent=True) or {}
    api_key = data.get('api_key', '').strip().lower()
    quantidade = int(data.get('quantidade', 10))

    if not api_key:
        return jsonify({"success": False, "error": "Usuario nao identificado."}), 400

    res = creditar_usuario_por_email(api_key, quantidade)

    if res:
        registrar_auditoria_admin("ADD_CREDITS", api_key, quantidade, f"novo_saldo={res[0]}")
        return jsonify({"success": True, "novo_saldo": res[0], "limite_dispositivos": res[1]}), 200
    return jsonify({"success": False, "error": "Conta nao encontrada."}), 404

@app.route('/simular-parcelas-cartao', methods=['POST'])
def simular_parcelas_cartao():
    data = request.get_json(force=True, silent=True) or {}
    pacote_tipo = str(data.get('pacote', '30'))
    pacote = TABELA_PACOTES.get(pacote_tipo, TABELA_PACOTES['30'])
    valor_pix = float(pacote['valor'])
    valor_base_cartao, opcoes = calcular_opcoes_cartao(valor_pix)

    return jsonify({
        "success": True,
        "pacote": pacote_tipo,
        "creditos": pacote['creditos'],
        "valor_pix": valor_pix,
        "valor_base_cartao": valor_base_cartao,
        "opcoes_parcelamento": opcoes
    }), 200

@app.route('/criar-pagamento', methods=['POST'])
@rate_limit("criar_pagamento", limite=15, janela_segundos=60)
def criar_pagamento():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('api_key', '').strip().lower()
    pacote_tipo = str(data.get('pacote', '30'))
    device_session_id = data.get('device_id', '').strip() or f"ds_device_{random.randint(100000, 999999)}"
    cpf_pagador = data.get('cpf', '').strip()

    if not email:
        return jsonify({"success": False, "error": "Usuario nao identificado."}), 401

    pacote = TABELA_PACOTES.get(pacote_tipo, TABELA_PACOTES['30'])
    qtd_creditos = pacote['creditos']
    payer_obj = obter_dados_pagador(email, cpf_pagador)

    try:
        order_url = "https://api.mercadopago.com/v1/orders"
        idempotency_key = f"ds_pix_{random.randint(10000000, 99999999)}_{int(time.time())}"

        headers = {
            "Authorization": f"Bearer {mp_access_token}",
            "Content-Type": "application/json",
            "X-Idempotency-Key": idempotency_key,
            "X-meli-session-id": device_session_id
        }

        safe_ext_ref = f"ds_pkg{qtd_creditos}_{random.randint(100000, 999999)}"

        order_payload = {
            "type": "online",
            "external_reference": safe_ext_ref,
            "total_amount": str(pacote['valor']),
            "payer": payer_obj,
            "items": [
                {
                    "title": pacote['titulo'],
                    "category_id": "services",
                    "unit_price": str(pacote['valor']),
                    "quantity": 1
                }
            ],
            "transactions": {
                "payments": [
                    {
                        "amount": str(pacote['valor']),
                        "payment_method": {
                            "id": "pix",
                            "type": "bank_transfer",
                            "statement_descriptor": "DENTAL SMILE"
                        }
                    }
                ]
            }
        }

        resp = requests.post(order_url, json=order_payload, headers=headers, timeout=30)
        order_response = resp.json()

        if resp.status_code not in [200, 201]:
            raise Exception(f"Erro ao criar Order Pix no Mercado Pago: {order_response}")

        order_id = str(order_response.get("id"))

        try:
            conn = get_db_connection()
            with conn:
                with conn.cursor() as cur:
                    cur.execute("""
                        INSERT INTO pedidos_mp (order_id, email_dentista, qtd_creditos, creditado, metodo_pagamento, valor_pago, parcelas)
                        VALUES (%s, %s, %s, FALSE, 'pix', %s, 1)
                        ON CONFLICT (order_id) DO NOTHING;
                    """, (order_id, email, qtd_creditos, str(pacote['valor'])))
            conn.close()
        except Exception as db_pedido_err:
            print(f"Aviso ao registrar pedido_mp Pix: {db_pedido_err}")

        transactions = order_response.get("transactions", {})
        payments_list = transactions.get("payments", [])
        payment_id = None
        qr_data = ""
        qr_base64 = ""

        if payments_list:
            first_payment = payments_list[0]
            payment_id = first_payment.get("id")
            payment_method = first_payment.get("payment_method", {})
            qr_data = payment_method.get("qr_code", "")
            qr_base64 = payment_method.get("qr_code_base64", "")

        print(f"[ORDER PIX CRIADA] Order ID: {order_id} | Payment ID: {payment_id} | Usuario: {email} | Creditos: {qtd_creditos}")

        return jsonify({
            "success": True,
            "payment_id": payment_id,
            "order_id": order_id,
            "qr_code": qr_data,
            "qr_code_base64": qr_base64,
            "valor": float(pacote['valor']),
            "creditos": qtd_creditos
        }), 200

    except Exception as e:
        print(f"Erro ao criar pagamento Pix via Orders API oficial: {str(e)}")
        traceback.print_exc()
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/criar-pagamento-cartao', methods=['POST'])
@rate_limit("criar_pagamento_cartao", limite=15, janela_segundos=60)
def criar_pagamento_cartao():
    data = request.get_json(force=True, silent=True) or {}
    email = data.get('api_key', '').strip().lower()
    pacote_tipo = str(data.get('pacote', '30'))
    card_token = data.get('card_token', '').strip()
    payment_method_id = data.get('payment_method_id', '').strip().lower()
    parcelas = int(data.get('installments', 1) or 1)
    device_session_id = data.get('device_id', '').strip() or f"ds_device_{random.randint(100000, 999999)}"
    cpf_pagador = data.get('cpf', '').strip()

    if not email:
        return jsonify({"success": False, "error": "Usuario nao identificado."}), 401

    if not card_token:
        return jsonify({"success": False, "error": "Token do cartao nao informado."}), 400

    if parcelas < 1 or parcelas > 10:
        parcelas = 1

    pacote = TABELA_PACOTES.get(pacote_tipo, TABELA_PACOTES['30'])
    qtd_creditos = pacote['creditos']
    valor_base_cartao, opcoes = calcular_opcoes_cartao(pacote['valor'])
    opcao_escolhida = next((o for o in opcoes if o["parcelas"] == parcelas), opcoes[0])
    valor_order_str = f"{valor_base_cartao:.2f}"

    try:
        order_url = "https://api.mercadopago.com/v1/orders"
        idempotency_key = f"ds_cc_{random.randint(10000000, 99999999)}_{int(time.time())}"

        headers = {
            "Authorization": f"Bearer {mp_access_token}",
            "Content-Type": "application/json",
            "X-Idempotency-Key": idempotency_key,
            "X-meli-session-id": device_session_id
        }

        safe_ext_ref = f"ds_cc_pkg{qtd_creditos}_{random.randint(100000, 999999)}"
        pm_id = payment_method_id or "master"

        payment_method_obj = {
            "id": pm_id,
            "type": "credit_card",
            "token": card_token,
            "installments": parcelas,
            "statement_descriptor": "DENTAL SMILE"
        }

        tentativas_payer = [
            obter_dados_pagador(email, cpf_pagador, incluir_nome=False),
            obter_dados_pagador(email, cpf_pagador, incluir_nome=False, email_override="comprador_teste@dentalsmile.ia.br")
        ]

        resp = None
        order_response = {}
        for idx_p, payer_candidato in enumerate(tentativas_payer):
            order_payload = {
                "type": "online",
                "processing_mode": "automatic",
                "external_reference": safe_ext_ref,
                "total_amount": valor_order_str,
                "payer": payer_candidato,
                "items": [
                    {
                        "title": f"{pacote['titulo']} (Cartao)",
                        "category_id": "services",
                        "unit_price": valor_order_str,
                        "quantity": 1
                    }
                ],
                "transactions": {
                    "payments": [
                        {
                            "amount": valor_order_str,
                            "payment_method": payment_method_obj
                        }
                    ]
                }
            }

            headers_tentativa = dict(headers)
            headers_tentativa["X-Idempotency-Key"] = f"{idempotency_key}_p{idx_p}"

            resp = requests.post(order_url, json=order_payload, headers=headers_tentativa, timeout=30)
            order_response = resp.json()

            if resp.status_code in [200, 201] or resp.status_code != 422:
                break

        if resp is None or resp.status_code not in [200, 201]:
            status_code_log = resp.status_code if resp is not None else "N/A"
            print(f"[ERRO ORDER CARTAO MP] Status {status_code_log}: {order_response}")
            msg_erro = "Pagamento nao autorizado pela operadora do cartao."
            if isinstance(order_response, dict):
                errors_list = order_response.get("errors", [])
                if errors_list and isinstance(errors_list, list):
                    msg_erro = errors_list[0].get("message", msg_erro)
            return jsonify({"success": False, "error": msg_erro, "detalhes": order_response}), 400

        order_id = str(order_response.get("id"))
        order_status = str(order_response.get("status", "")).lower()
        order_status_detail = str(order_response.get("status_detail", "")).lower()

        payments_list = order_response.get("transactions", {}).get("payments", [])
        payment_id = None
        payment_status = ""
        payment_status_detail = ""
        if payments_list and isinstance(payments_list, list):
            first_payment = payments_list[0]
            payment_id = first_payment.get("id")
            payment_status = str(first_payment.get("status", "")).lower()
            payment_status_detail = str(first_payment.get("status_detail", "")).lower()

        aprovado = (order_status in ["processed", "paid", "approved"]) or (payment_status in ["approved", "processed"])
        novo_saldo = None

        conn = get_db_connection()
        with conn:
            with conn.cursor() as cur:
                cur.execute("""
                    INSERT INTO pedidos_mp (order_id, email_dentista, qtd_creditos, creditado, metodo_pagamento, valor_pago, parcelas)
                    VALUES (%s, %s, %s, %s, 'credit_card', %s, %s)
                    ON CONFLICT (order_id) DO NOTHING;
                """, (order_id, email, qtd_creditos, aprovado, f"{opcao_escolhida['total_comprador']:.2f}", parcelas))
        conn.close()

        if aprovado:
            res = creditar_usuario_por_email(email, qtd_creditos)
            novo_saldo = res[0] if res else None
            print(f"[CARTAO APROVADO NA HORA] Order: {order_id} | Usuario: {email} | +{qtd_creditos} CR | Saldo: {novo_saldo}")
            return jsonify({
                "success": True,
                "aprovado": True,
                "status": "approved",
                "order_id": order_id,
                "payment_id": payment_id,
                "creditos": qtd_creditos,
                "novo_saldo": novo_saldo,
                "parcelas": parcelas,
                "total_pago": opcao_escolhida["total_comprador"],
                "message": f"Pagamento aprovado! +{qtd_creditos} creditos adicionados a sua conta."
            }), 200

        if order_status in ["action_required", "in_process", "pending"] or payment_status in ["in_process", "pending"]:
            print(f"[CARTAO EM ANALISE] Order: {order_id} | status={order_status} | detail={payment_status_detail}")
            return jsonify({
                "success": True,
                "aprovado": False,
                "status": "pending",
                "order_id": order_id,
                "payment_id": payment_id,
                "message": "Pagamento em analise pela operadora. Assim que aprovar, seus creditos serao liberados automaticamente!"
            }), 200

        print(f"[CARTAO RECUSADO] Order: {order_id} | status={order_status} | detail={payment_status_detail or order_status_detail}")
        return jsonify({
            "success": False,
            "aprovado": False,
            "status": "rejected",
            "status_detail": payment_status_detail or order_status_detail,
            "error": "Cartao recusado pela operadora. Verifique os dados ou tente outro cartao/Pix."
        }), 400

    except Exception as e:
        print(f"Erro critico no pagamento com cartao: {str(e)}")
        traceback.print_exc()
        return jsonify({"success": False, "error": str(e)}), 500

@app.route('/webhook-mercadopago', methods=['GET', 'POST'])
def webhook_mercadopago():
    if request.method == 'GET':
        return jsonify({"status": "verified"}), 200

    data = request.get_json(force=True, silent=True) or {}
    query_params = request.args.to_dict()

    evento_tipo = data.get("type") or query_params.get("type") or ""
    data_obj = data.get("data", {}) if isinstance(data.get("data"), dict) else {}
    recurso_id = data_obj.get("id") or data.get("id") or query_params.get("data.id") or ""
    ext_ref_query = query_params.get("data.external_reference") or ""
    notif_id = str(data.get("id") or query_params.get("id") or recurso_id or "").strip()
    webhook_event_id = f"{evento_tipo}:{recurso_id}:{notif_id}" if (evento_tipo or recurso_id) else ""

    print(f"[WEBHOOK RECEBIDO] tipo={evento_tipo} | id={recurso_id} | event_id={webhook_event_id} | ext_ref={ext_ref_query}")

    try:
        if webhook_event_id:
            conn_ev = get_db_connection()
            with conn_ev:
                with conn_ev.cursor() as cur_ev:
                    cur_ev.execute("""
                        INSERT INTO webhook_eventos (webhook_event_id, evento_tipo, recurso_id)
                        VALUES (%s, %s, %s)
                        ON CONFLICT (webhook_event_id) DO NOTHING
                        RETURNING webhook_event_id;
                    """, (webhook_event_id, evento_tipo, str(recurso_id)))
                    inserido = cur_ev.fetchone()
            conn_ev.close()
            if not inserido:
                print(f"[WEBHOOK REPLAY IGNORADO] event_id={webhook_event_id}")
                return jsonify({"status": "duplicate_ignored"}), 200

        headers_mp = {
            "Authorization": f"Bearer {mp_access_token}",
            "Content-Type": "application/json"
        }

        if evento_tipo == "order" or str(recurso_id).startswith("ORD"):
            order_id = str(recurso_id)
            resp_order = requests.get(f"https://api.mercadopago.com/v1/orders/{order_id}", headers=headers_mp, timeout=20)
            if resp_order.status_code not in [200, 201]:
                print(f"[WEBHOOK ORDER ERRO] Status {resp_order.status_code}: {resp_order.text}")
                return jsonify({"status": "ignored"}), 200

            order_info = resp_order.json()
            order_status = str(order_info.get("status", "")).lower()
            ext_ref = str(order_info.get("external_reference") or ext_ref_query or "")

            payments_list = order_info.get("transactions", {}).get("payments", [])
            payment_status = ""
            if payments_list and isinstance(payments_list, list):
                payment_status = str(payments_list[0].get("status", "")).lower()

            aprovado = (order_status in ["processed", "paid", "approved"]) or (payment_status in ["approved", "processed"])
            print(f"[WEBHOOK ORDER] order_id={order_id} | order_status={order_status} | payment_status={payment_status} | aprovado={aprovado}")

            if aprovado:
                email_dentista = None
                qtd_creditos = 0
                ja_creditado = False

                conn = get_db_connection()
                with conn:
                    with conn.cursor() as cur:
                        cur.execute("SELECT email_dentista, qtd_creditos, creditado FROM pedidos_mp WHERE order_id = %s;", (order_id,))
                        pedido_row = cur.fetchone()
                        if pedido_row:
                            email_dentista = pedido_row[0]
                            qtd_creditos = int(pedido_row[1] or 0)
                            ja_creditado = bool(pedido_row[2])

                        if ja_creditado:
                            conn.close()
                            print(f"[WEBHOOK ORDER DUPLICADO] order_id={order_id} ja creditado anteriormente.")
                            return jsonify({"status": "success"}), 200

                        if not email_dentista:
                            payer_info = order_info.get("payer", {})
                            if isinstance(payer_info, dict) and payer_info.get("email"):
                                email_dentista = payer_info.get("email").strip().lower()

                        if not qtd_creditos:
                            items_info = order_info.get("items", [])
                            if items_info and isinstance(items_info, list):
                                titulo_item = str(items_info[0].get("title", ""))
                                if "100" in titulo_item:
                                    qtd_creditos = 100
                                elif "30" in titulo_item:
                                    qtd_creditos = 30
                                elif "10" in titulo_item:
                                    qtd_creditos = 10

                        if email_dentista and qtd_creditos > 0:
                            res = creditar_usuario_por_email(email_dentista, qtd_creditos)
                            cur.execute("UPDATE pedidos_mp SET creditado = TRUE WHERE order_id = %s;", (order_id,))
                            print(f"[CREDITOS ENTREGUES VIA ORDER] email={email_dentista} | +{qtd_creditos} | novo_saldo={res}")
                        else:
                            print(f"[WEBHOOK ORDER SEM DADOS COMPLETOS] email={email_dentista} | creditos={qtd_creditos} | ext_ref={ext_ref}")
                conn.close()

            return jsonify({"status": "success"}), 200

        payment_id = recurso_id
        if not payment_id and "resource" in data:
            resource = str(data.get("resource", ""))
            if "payments" in resource:
                payment_id = resource.split("/")[-1]

        if not payment_id:
            return jsonify({"status": "ignored"}), 200

        payment_result = sdk.payment().get(payment_id)
        payment_obj = payment_result.get("response", {})

        status = str(payment_obj.get("status", "")).lower()
        metadata = payment_obj.get("metadata", {}) if isinstance(payment_obj.get("metadata"), dict) else {}

        email_dentista = metadata.get("email_dentista") or (payment_obj.get("payer") or {}).get("email")
        qtd_creditos = int(metadata.get("qtd_creditos", 0) or 0)

        if status == "approved" and email_dentista and qtd_creditos > 0:
            res = creditar_usuario_por_email(email_dentista, qtd_creditos)
            print(f"[CREDITOS ENTREGUES VIA PAYMENT] email={email_dentista} | +{qtd_creditos} | novo_saldo={res}")

        return jsonify({"status": "success"}), 200

    except Exception as e:
        print(f"Erro no Webhook do Mercado Pago: {str(e)}")
        traceback.print_exc()
        return jsonify({"status": "error", "message": str(e)}), 500

@app.route('/process-smile', methods=['POST'])
@rate_limit("process_smile", limite=20, janela_segundos=60)
def process_smile():
    data = request.get_json(force=True, silent=True) or {}
    api_key = data.get('api_key', '').strip().lower()
    device_id = data.get('device_id', '').strip()
    caso_referencia = normalizar_caso_referencia(data.get('caso_referencia') or data.get('caso_clinico') or data.get('foto_id')) or None
    seed_override = data.get('seed')
    prompt_ver_override = data.get('prompt_version')
    prompt_hash_override = data.get('prompt_hash')
    res_override = data.get('resolution')

    if not api_key:
        return jsonify({"success": False, "error": "Faca login e valide seu e-mail para simular."}), 401

    cobrar_credito_nesta_execucao = not (LAB_MODE and not LAB_COBRAR_CREDITOS)

    conn = get_db_connection()
    try:
        with conn:
            with conn.cursor() as cur:
                cur.execute("SELECT creditos, email_verificado, limite_dispositivos FROM usuarios WHERE api_key = %s OR email = %s;", (api_key, api_key))
                user = cur.fetchone()

                if not user:
                    conn.close()
                    return jsonify({"success": False, "error": "Conta nao encontrada."}), 404

                creditos_atuais, email_verificado, limite_disp = user
                limite_disp = limite_disp or 1

                if not email_verificado:
                    conn.close()
                    return jsonify({"success": False, "error": "Valide seu e-mail antes de realizar simulacoes."}), 403

                permitido, msg_disp = validar_limite_dispositivo(cur, api_key, device_id, limite_disp)
                if not permitido:
                    conn.close()
                    return jsonify({"success": False, "error": msg_disp}), 403

                if cobrar_credito_nesta_execucao and creditos_atuais <= 0:
                    conn.close()
                    return jsonify({"success": False, "error": "Creditos insuficientes."}), 403
    except Exception as e:
        conn.close()
        return jsonify({"success": False, "error": str(e)}), 500

    image_b64 = data.get('image')
    raw_color = data.get('color') or 'bl2'

    if not image_b64:
        conn.close()
        return jsonify({"success": False, "error": "Nenhuma imagem enviada."}), 400

    replicate_token = (os.environ.get("REPLICATE_API_TOKEN") or "").strip()
    if not replicate_token:
        conn.close()
        return jsonify({"success": False, "error": "Token do Replicate nao configurado no servidor."}), 500

    try:
        t0 = time.time()
        if "," in image_b64:
            image_b64 = image_b64.split(",")[1]

        raw_bytes = base64.b64decode(image_b64)
        arquivo_kb = round(len(raw_bytes) / 1024.0, 1)
        orig_image = Image.open(io.BytesIO(raw_bytes))
        orig_image = ImageOps.exif_transpose(orig_image) or orig_image

        raw_w, raw_h = orig_image.size
        raw_mp = calcular_mp(raw_w, raw_h)

        rgb_image = orig_image.convert("RGB")
        max_lado = 2500
        if max(rgb_image.size) > max_lado:
            rgb_image.thumbnail((max_lado, max_lado), Image.Resampling.LANCZOS)

        proc_w, proc_h = rgb_image.size
        proc_mp = calcular_mp(proc_w, proc_h)

        (
            cor_norm,
            prompt_text,
            prompt_template,
            p_hash,
            versao_efetiva,
            resolucao_efetiva,
            seed_usada,
            origem_seed
        ) = obter_config_simulacao(
            raw_color,
            caso_referencia,
            seed_override,
            prompt_ver_override,
            prompt_hash_override,
            res_override
        )

        ref_info = ESCALA_BL_REFERENCIA.get(cor_norm, ESCALA_BL_REFERENCIA['bl2'])
        is_gold = (p_hash == PROMPT_GOLD_HASH)
        gold_tag = "GOLD" if is_gold else "VAR"

        print("=" * 64)
        print(f"[ENTRADA RECEBIDA] Usuario: {api_key} | Caso: {caso_referencia or 'N/A'} | Device: {device_id or 'N/A'} | Cor: {cor_norm.upper()} (raw={raw_color}) | Ref: {ref_info['tons']}")
        print(f"[DIMENSOES RAW] {raw_w}x{raw_h} ({raw_mp:.2f} MP) | Peso: {arquivo_kb} KB")
        print(f"[DIMENSOES PROC] {proc_w}x{proc_h} ({proc_mp:.2f} MP) | Proporcao preservada")
        print(f"[PROMPT HASH] {p_hash} [{gold_tag}] | Versao: {versao_efetiva} | Res: {resolucao_efetiva} | Seed: {seed_usada} ({origem_seed}) | LAB={LAB_MODE}")
        print(f"[PROMPT TEXTO] Chars: {len(prompt_text)}\n{prompt_text}")
        print("=" * 64)

        buf_rep = io.BytesIO()
        rgb_image.save(buf_rep, format="JPEG", quality=98, optimize=True)
        rep_jpg_bytes = buf_rep.getvalue()
        original_processed_b64 = base64.b64encode(rep_jpg_bytes).decode('utf-8')

        headers = {
            "Authorization": f"Bearer {replicate_token}",
            "Content-Type": "application/json"
        }

        t_upload = time.time()
        print(f"[REPLICATE UPLOAD] Enviando {proc_w}x{proc_h} ({proc_mp:.2f} MP) | JPEG q98 ({len(rep_jpg_bytes) / 1024:.1f} KB)...")
        file_resp = requests.post(
            "https://api.replicate.com/v1/files",
            headers={"Authorization": f"Bearer {replicate_token}"},
            files={"content": ("image.jpg", rep_jpg_bytes, "image/jpeg")},
            timeout=20
        )
        if file_resp.status_code not in [200, 201]:
            raise Exception(f"Erro ao enviar imagem para o Replicate: {file_resp.text}")
        upload_elapsed = time.time() - t_upload
        print(f"[REPLICATE UPLOAD] Concluido em {upload_elapsed:.2f}s | Status: {file_resp.status_code}")

        file_data = file_resp.json()
        input_image_url = file_data.get("urls", {}).get("get") or file_data.get("url")

        t_ia = time.time()
        print(f"[REPLICATE IA] Disparando black-forest-labs/flux-2-pro | aspect_ratio=match_input_image | resolution={resolucao_efetiva} | output_format=png | seed={seed_usada} ({origem_seed})...")

        payload = {
            "input": {
                "prompt": prompt_text,
                "input_images": [input_image_url],
                "aspect_ratio": "match_input_image",
                "resolution": resolucao_efetiva,
                "seed": seed_usada,
                "output_format": "png",
                "safety_tolerance": 2
            }
        }

        response = requests.post(
            "https://api.replicate.com/v1/models/black-forest-labs/flux-2-pro/predictions",
            json=payload,
            headers=headers,
            timeout=30
        )

        if response.status_code not in [200, 201]:
            raise Exception(f"Erro na API do Replicate ({response.status_code}): {response.text}")

        pred_data = response.json()
        pred_id = pred_data.get("id", "N/A")
        get_url = pred_data.get("urls", {}).get("get")
        print(f"[REPLICATE IA] Prediction criada: id={pred_id} | seed={seed_usada} | status_inicial={pred_data.get('status')}")

        if not get_url:
            raise Exception("URL de rastreio do Replicate nao retornada.")

        image_url = None
        max_espera_segundos = 75
        for idx_poll in range(37):
            if (time.time() - t_ia) >= max_espera_segundos:
                break
            time.sleep(2)
            poll_resp = requests.get(get_url, headers=headers, timeout=15)
            if poll_resp.status_code not in [200, 201]:
                raise Exception(f"Falha ao consultar status no Replicate ({poll_resp.status_code}).")
            poll_data = poll_resp.json()
            status = poll_data.get("status")

            if status == "succeeded":
                output = poll_data.get("output")
                if isinstance(output, list) and len(output) > 0:
                    image_url = output[0]
                else:
                    image_url = output
                ia_elapsed = time.time() - t_ia
                print(f"[REPLICATE IA] Concluida em {ia_elapsed:.2f}s (poll #{idx_poll + 1}) | id={pred_id} | URL gerada: {str(image_url)[:80]}...")
                break
            elif status in ["failed", "canceled"]:
                raise Exception(f"Processamento da IA {status}: {poll_data.get('error')}")

        if not image_url:
            conn.close()
            print(f"[REPLICATE IA] Timeout apos {time.time() - t_ia:.2f}s (limite {max_espera_segundos}s).")
            return jsonify({
                "success": False,
                "error": "A simulacao demorou alem do limite de 75s no servidor de IA. Tente novamente em instantes."
            }), 504

        t_ret = time.time()
        img_download = requests.get(image_url, timeout=25)
        if img_download.status_code != 200:
            raise Exception(f"Erro ao baixar imagem gerada: {img_download.status_code}")

        download_bytes = img_download.content
        ai_image_raw = Image.open(io.BytesIO(download_bytes))
        raw_ai_w, raw_ai_h = ai_image_raw.size
        raw_ai_mp = calcular_mp(raw_ai_w, raw_ai_h)
        raw_ai_format = ai_image_raw.format or "PNG"

        ai_image_rgb = ai_image_raw.convert("RGB")
        out_w, out_h = ai_image_rgb.size
        out_mp = calcular_mp(out_w, out_h)

        buffered_out = io.BytesIO()
        ai_image_rgb.save(buffered_out, format="JPEG", quality=95, optimize=True)
        out_jpg_bytes = buffered_out.getvalue()
        processed_b64 = base64.b64encode(out_jpg_bytes).decode('utf-8')
        ret_elapsed = time.time() - t_ret
        total_elapsed = time.time() - t0

        print(f"[RETORNO IA BRUTO] Formato: {raw_ai_format} | Dimensoes: {raw_ai_w}x{raw_ai_h} ({raw_ai_mp:.2f} MP) | Peso: {len(download_bytes) / 1024:.1f} KB")
        print(f"[SAIDA FINAL APP] JPEG q95 | Dimensoes: {out_w}x{out_h} ({out_mp:.2f} MP) | Peso: {len(out_jpg_bytes) / 1024:.1f} KB | Download+Proc: {ret_elapsed:.2f}s | Total: {total_elapsed:.2f}s")

        with conn:
            with conn.cursor() as cur:
                if cobrar_credito_nesta_execucao:
                    cur.execute("UPDATE usuarios SET creditos = creditos - 1 WHERE api_key = %s OR email = %s RETURNING creditos;", (api_key, api_key))
                    novo_saldo = cur.fetchone()[0]
                else:
                    novo_saldo = creditos_atuais

                registrar_prompt_catalogo(cur, p_hash, versao_efetiva, prompt_template)

                cur.execute("""
                    INSERT INTO simulacoes (
                        email_dentista, caso_referencia, seed_usada, origem_seed, cor,
                        prompt_version, prompt_hash, is_prompt_gold, resolution,
                        prediction_id, tempo_segundos, raw_w, raw_h, arquivo_kb
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                    RETURNING id;
                """, (
                    api_key, caso_referencia, seed_usada, origem_seed, cor_norm,
                    versao_efetiva, p_hash, is_gold, resolucao_efetiva,
                    pred_id, round(total_elapsed, 2), raw_w, raw_h, arquivo_kb
                ))
                simulacao_id = cur.fetchone()[0]

        conn.close()

        print("=" * 64)
        print(f"[RESUMO SIMULACAO #{simulacao_id}] Caso: {caso_referencia or 'N/A'} | Cor: {cor_norm.upper()} | Seed: {seed_usada} ({origem_seed}) | Prompt: {versao_efetiva} (#{p_hash}/{gold_tag}) | Res: {resolucao_efetiva} | Pred: {pred_id} | Raw: {raw_w}x{raw_h} ({arquivo_kb}KB) -> Saida: {out_w}x{out_h} ({out_mp:.2f}MP) | Creditos restantes: {novo_saldo}")
        print("=" * 64)

        return jsonify({
            "success": True,
            "original_image": original_processed_b64,
            "processed_image": processed_b64,
            "creditos_restantes": novo_saldo,
            "seed_usada": seed_usada,
            "simulacao_id": simulacao_id,
            "caso_referencia": caso_referencia,
            "prompt_version": versao_efetiva,
            "prompt_hash": p_hash,
            "is_prompt_gold": is_gold,
            "resolution": resolucao_efetiva
        }), 200

    except Exception as e:
        try:
            conn.rollback()
            conn.close()
        except Exception:
            pass
        print(f"Erro critico no backend: {str(e)}")
        traceback.print_exc()
        return jsonify({"success": False, "error": str(e)}), 500

if __name__ == '__main__':
    port = int(os.environ.get("PORT", 5000))
    app.run(host='0.0.0.0', port=port)