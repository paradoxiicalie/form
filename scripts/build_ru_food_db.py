#!/usr/bin/env python3
"""
Compiles an offline Russian food & barcode database (form/ru_food_v3.sqlite)
with SQLite FTS5 prefix indexing and strict pack_weight_g / piece_weight_g separation.

Sources:
1. Streaming OpenFoodFacts bulk TSV export (filtered for Russia / CIS / 460-469 / Cyrillic / RU brands).
2. Existing curated LOCAL_FOOD_DB and RU_BARCODE_DB from index.html.
3. Built-in verified CURATED_RU_PRODUCTS (whole foods + flagship RU branded snacks).
"""

import argparse
import concurrent.futures
import html
import json
import os
import re
import sqlite3
import ssl
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from curated_ru_dishes_and_brands import CURATED_DISHES_AND_BRANDS

SEARCHALICIOUS_URL = "https://search.openfoodfacts.org/search"
DEFAULT_CACHE_PATH = "/tmp/off_ru_candidates_v3_4.jsonl"
SEARCH_FIELDS = "code,product_name,product_name_ru,generic_name,generic_name_ru,brands,nutriments,quantity,product_quantity,serving_size,serving_quantity,unique_scans_n,completeness,countries_tags"

ROOT_DIR = Path(__file__).resolve().parent.parent
INDEX_HTML_PATH = ROOT_DIR / "index.html"
OUTPUT_DB_PATH = ROOT_DIR / "form" / "ru_food_v3.sqlite"

MAX_DB_PRODUCTS = 45000

CYRILLIC_RE = re.compile(r"[а-яА-ЯёЁ]")
LATIN_RE = re.compile(r"[a-zA-Z]")
NON_ALNUM_RE = re.compile(r"[^0-9a-zа-я]+")
MULTI_SPACE_RE = re.compile(r"\s+")
DOUBLE_CHAR_RE = re.compile(r"([a-zа-я])\1+")

RU_BRAND_KEYWORDS = (
    "barni", "барни", "dr. korner", "dr korner", "корнер", "bombbar", "бомббар",
    "snaq fabriq", "chikalab", "чикалаб", "exponenta", "экспонента", "epica", "эпика",
    "teos", "теос", "makfa", "макфа", "barilla", "барилла", "bonduelle", "бондюэль",
    "hochland", "хохланд", "almette", "альметте", "president", "президент",
    "danissimo", "даниссимо", "actibio", "актибио", "danone", "данон", "ehrmann", "эрман",
    "alpro", "алпро", "nemoloko", "немолоко", "пестрав", "простоквашино",
    "савушкин", "вкусвилл", "vkusvill", "самокат", "samokat", "яшкино", "мираторг", "miratorg",
    "петелинка", "индилайт", "indilight", "домик в деревне", "чудо", "фрутоняня", "агуша",
    "добрый", "черкизово", "velkom", "велком", "останкино", "вязанка", "папа может", "дымов",
    "sloboda", "слобода", "махеев", "ряба", "astoria", "балтимор",
    "calve", "heinz", "хайнц", "kikkoman", "sen soy", "сен сой", "santa maria", "kotanyi",
    "nescafe", "jacobs", "якобс", "lavazza", "paulig", "carte noire",
    "milka", "милка", "alpen gold", "snickers", "mars", "twix", "bounty", "kitkat", "picnic", "nuts",
    "ritter sport", "риттер", "schogetten", "kinder", "ferrero", "raffaello", "nutella", "нутелла",
    "oreo", "belvita", "tuc", "haribo", "skittles", "chupa",
    "lays", "lay's", "pringles", "cheetos", "doritos", "yashkino", "ozera", "kdv",
    "бабаевский", "красный октябрь", "рот фронт", "вдохновение", "коровка", "аленка", "коркунов",
    "азовская", "белевск", "шарлиз", "хлебный спас", "любятово", "юбилейное", "коломенское",
    "красная цена", "моя цена", "маркет перекресток", "зеленая линия", "global village",
    "lenta", "лента", "globus", "глобус", "ашан", "auchan", "spar", "metro chef",
    "fitneshock", "fitnesshock", "protein rex", "bionova", "bite", "bootybar", "soj", "primebar",
    "увелка", "uvelka", "мистраль", "mistral", "националь", "щебекинск", "federici", "maltagliati",
    "de cecco", "borges", "monini", "mutti", "дядя ваня", "пиканта", "помидорка",
    "ростагрокомплекс", "александров", "свитлогорье", "эконива", "вкуснотеево", "чебаркуль",
    "пармалат", "parmalat", "брест-литовск", "тысяча озер", "ламбер", "bonfesto", "galbani",
    "санта бремор", "русское море", "меридиан", "vici",
    "сибирская коллекция", "ермолино", "горячая штучка", "сытоедов", "4 сезона",
    "вкусно и точка", "rostic", "ростикс", "додо", "dodo", "burger king", "бургер кинг", "теремок",
    "сады придонья", "rich", "черноголовка", "святой источник", "borjomi", "боржоми", "ессентуки",
    "adrenaline", "red bull", "monster", "burn", "flash up", "gorilla", "lit energy",
    "джинн", "от мартина", "бабкины", "первый вкус", "ирбитск", "село зеленое",
    "коровка из кореновки", "стародворье", "слово мясника", "бульмени", "чебупели",
    "славянка", "акконд", "evervess", "эвервесс", "фрутмотив",
)

# Products where pack_weight_g MUST NEVER leak into piece_weight_g
MULTI_OR_BULK_RE = re.compile(
    r"(хлебц|печень|крекер|сушк|баранк|пряник|вафл|круп|гречк|рис\b|овсян|геркулес|"
    r"макарон|спагетти|вермишел|лапш|хлопь|мюсли|гранол|молок|кефир|ряженк|йогурт|"
    r"сметан|творог|сливк|сыр\b|масло\b|паста|соус|кетчуп|майонез|чипс|сухарик|"
    r"орех|миндал|фундук|кешью|арахис|семечк|конфет|драже|мармелад|зефир|пастил|"
    r"пельмен|вареник|нарезк|колбас|сосиск|сардельк|фарш|филе|грудк|бедро|голень|"
    r"пачк|упаковк|коробк|пакет|бутыл|банк|контейнер|сок\b|напиток|вода|чай\b|кофе)",
    re.IGNORECASE,
)

# Products that are typically sold 1 item per small wrapper (<= 120g) OR multi-piece with known unit
SINGLE_PACK_ITEM_RE = re.compile(
    r"(батончик|сырок|глазирован|круассан|пирожное|бисквит|онигири|сэндвич|булочк|маффин|кекс|пончик)",
    re.IGNORECASE,
)

DRY_BAKERY_HIGH_CAL_RE = re.compile(
    r"(барни|barni|бисквит|печень|вафл|шоколад|хлебц|крекер|батончик|пряник|конфет|чипс|паста\s+арахис)",
    re.IGNORECASE,
)

ZERO_CAL_DRINK_RE = re.compile(
    r"(вода|water|чай|tea|кофе|coffee|американо|эспрессо|zero|зиро|без\s*сахар|сахарозаменител|стевия|эритрит|соль)",
    re.IGNORECASE,
)

BRAND_ALIASES: List[Tuple[str, str]] = [
    ("барни", "barni медвежонок"),
    ("barni", "барни медвежонок"),
    ("barilla", "барилла барила макароны паста"),
    ("барилла", "barilla барила"),
    ("bonduelle", "бондюэль бондюель"),
    ("бондюэль", "bonduelle бондюель"),
    ("korner", "корнер хлебцы доктор корнер"),
    ("корнер", "korner dr korner"),
    ("bombbar", "бомббар бомбар"),
    ("бомббар", "bombbar бомбар"),
    ("chikalab", "чикалаб"),
    ("чикалаб", "chikalab"),
    ("snaq", "снак фабрик snaqer"),
    ("exponenta", "экспонента"),
    ("экспонента", "exponenta"),
    ("epica", "эпика"),
    ("эпика", "epica"),
    ("teos", "теос савушкин"),
    ("теос", "teos"),
    ("пестравск", "pestravsky"),
    ("яшкино", "yashkino kdv"),
    ("yashkino", "яшкино"),
    ("макфа", "makfa"),
    ("makfa", "макфа"),
    ("увелка", "uvelka"),
    ("uvelka", "увелка"),
    ("мистраль", "mistral"),
    ("mistral", "мистраль"),
    ("вкусвилл", "vkusvill вв"),
    ("vkusvill", "вкусвилл"),
    ("самокат", "samokat"),
    ("samokat", "самокат"),
    ("мираторг", "miratorg"),
    ("miratorg", "мираторг"),
    ("индилайт", "indilight"),
    ("indilight", "индилайт"),
    ("простоквашино", "prostokvashino"),
    ("савушкин", "savushkin"),
    ("ростагрокомплекс", "александров бю александров"),
    ("александров", "ростагрокомплекс"),
    ("snickers", "сникерс"),
    ("сникерс", "snickers"),
    ("twix", "твикс"),
    ("mars", "марс"),
    ("bounty", "баунти"),
    ("kitkat", "киткат кит кат"),
    ("picnic", "пикник"),
    ("oreo", "орео"),
    ("belvita", "бельвита"),
    ("alpen gold", "альпен гольд алпен голд"),
    ("milka", "милка"),
    ("kinder", "киндер"),
    ("ferrero", "ферреро"),
    ("raffaello", "раффаэлло рафаэлло"),
    ("nutella", "нутелла нутела"),
    ("ritter", "риттер спорт"),
    ("schogetten", "шогеттен"),
    ("haribo", "харибо"),
    ("hochland", "хохланд"),
    ("хохланд", "hochland"),
    ("almette", "альметте алметте"),
    ("альметте", "almette"),
    ("president", "президент"),
    ("galbani", "гальбани"),
    ("bonfesto", "бонфесто"),
    ("alpro", "алпро альпро"),
    ("nemoloko", "немолоко"),
    ("немолоко", "nemoloko"),
    ("danissimo", "даниссимо"),
    ("actibio", "актибио активиа"),
    ("ehrmann", "эрманн эрман epica"),
    ("parmalat", "пармалат"),
    ("lays", "лейс лэйс чипсы"),
    ("pringles", "принглс принглз"),
    ("cheetos", "читос"),
    ("doritos", "доритос"),
    ("heinz", "хайнц"),
    ("calve", "кальве"),
    ("kikkoman", "киккоман"),
    ("sen soy", "сен сой"),
    ("santa maria", "санта мария"),
    ("kotanyi", "котани"),
    ("de cecco", "де чекко"),
    ("federici", "федеричи"),
    ("maltagliati", "мальтальяти"),
    ("borges", "борхес боргес"),
    ("monini", "монини"),
    ("mutti", "мутти"),
    ("dr oetker", "доктор эткер"),
    ("jacobs", "якобс"),
    ("nescafe", "нескафе"),
    ("lavazza", "лавацца"),
    ("paulig", "паулиг"),
    ("carte noire", "карт нуар"),
    ("borjomi", "боржоми"),
    ("red bull", "ред булл редбулл"),
    ("monster", "монстр энерджи"),
    ("adrenaline", "адреналин раш"),
    ("protein rex", "протеин рекс"),
    ("fitnesshock", "фитнес шок фитнесшок"),
    ("fitneshock", "фитнес шок фитнесшок"),
    ("bionova", "бионова"),
    ("bootybar", "бутибар"),
    ("rostic", "ростикс кфс kfc"),
    ("ростикс", "rostics kfc кфс"),
    ("додо", "dodo пицца"),
    ("dodo", "додо пицца"),
    ("burger king", "бургер кинг бк"),
    ("бургер кинг", "burger king бк"),
    ("вкусно и точка", "макдак макдональдс"),
]

# Built-in verified baseline whole foods & flagship Russian products
# Tuple/dict fields: name, brand, barcode, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, unit_label, popularity, source
CURATED_RU_PRODUCTS: List[Dict[str, Any]] = [
    # --- ЯЙЦА ---
    {"name": "Яйцо куриное С1 (сырое/вареное)", "brand": "", "barcode": None, "cal100": 157, "p100": 12.7, "f100": 11.5, "c100": 0.7, "pack_weight_g": None, "piece_weight_g": 55, "unit_label": "шт", "popularity": 15000, "source": "База РФ"},
    {"name": "Яйцо куриное С0 (крупное)", "brand": "", "barcode": None, "cal100": 157, "p100": 12.7, "f100": 11.5, "c100": 0.7, "pack_weight_g": None, "piece_weight_g": 65, "unit_label": "шт", "popularity": 14800, "source": "База РФ"},
    {"name": "Яйцо куриное С2", "brand": "", "barcode": None, "cal100": 157, "p100": 12.7, "f100": 11.5, "c100": 0.7, "pack_weight_g": None, "piece_weight_g": 45, "unit_label": "шт", "popularity": 14500, "source": "База РФ"},
    {"name": "Яичный белок (куриный)", "brand": "", "barcode": None, "cal100": 52, "p100": 11.0, "f100": 0.2, "c100": 0.7, "pack_weight_g": None, "piece_weight_g": 33, "unit_label": "шт", "popularity": 14200, "source": "База РФ"},
    {"name": "Яичный желток (куриный)", "brand": "", "barcode": None, "cal100": 322, "p100": 15.9, "f100": 26.5, "c100": 3.6, "pack_weight_g": None, "piece_weight_g": 18, "unit_label": "шт", "popularity": 13500, "source": "База РФ"},
    {"name": "Яйцо перепелиное", "brand": "", "barcode": None, "cal100": 168, "p100": 11.9, "f100": 13.1, "c100": 0.6, "pack_weight_g": None, "piece_weight_g": 11, "unit_label": "шт", "popularity": 13000, "source": "База РФ"},
    {"name": "Яичница-глазунья (без масла)", "brand": "", "barcode": None, "cal100": 157, "p100": 12.7, "f100": 11.5, "c100": 0.7, "pack_weight_g": None, "piece_weight_g": 52, "unit_label": "шт", "popularity": 13200, "source": "База РФ"},

    # --- МЯСО И ПТИЦА ---
    {"name": "Куриная грудка филе (сырое)", "brand": "", "barcode": None, "cal100": 113, "p100": 23.6, "f100": 1.9, "c100": 0.4, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 15000, "source": "База РФ"},
    {"name": "Куриная грудка филе (отварное / запеченное)", "brand": "", "barcode": None, "cal100": 158, "p100": 31.0, "f100": 3.2, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14900, "source": "База РФ"},
    {"name": "Филе бедра куриного без кожи (сырое)", "brand": "", "barcode": None, "cal100": 144, "p100": 19.6, "f100": 7.2, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14400, "source": "База РФ"},
    {"name": "Филе бедра куриного (приготовленное)", "brand": "", "barcode": None, "cal100": 185, "p100": 24.5, "f100": 9.5, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14200, "source": "База РФ"},
    {"name": "Филе грудки индейки (сырое)", "brand": "", "barcode": None, "cal100": 104, "p100": 21.6, "f100": 1.5, "c100": 0.3, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14500, "source": "База РФ"},
    {"name": "Филе индейки (отварное / запеченное)", "brand": "", "barcode": None, "cal100": 145, "p100": 29.0, "f100": 2.6, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14300, "source": "База РФ"},
    {"name": "Говядина вырезка постная (сырая)", "brand": "", "barcode": None, "cal100": 142, "p100": 21.0, "f100": 6.4, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14000, "source": "База РФ"},
    {"name": "Говядина постная (тушеная / вареная)", "brand": "", "barcode": None, "cal100": 198, "p100": 28.0, "f100": 9.2, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Фарш говяжий постный (сырой)", "brand": "", "barcode": None, "cal100": 170, "p100": 20.0, "f100": 10.0, "c100": 0.0, "pack_weight_g": 400, "piece_weight_g": None, "unit_label": "г", "popularity": 13600, "source": "База РФ"},
    {"name": "Свиная вырезка (сырая)", "brand": "", "barcode": None, "cal100": 142, "p100": 21.0, "f100": 6.0, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13400, "source": "База РФ"},

    # --- РЫБА И МОРЕПРОДУКТЫ ---
    {"name": "Лосось / Семга филе (свежий)", "brand": "", "barcode": None, "cal100": 208, "p100": 20.4, "f100": 13.4, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14000, "source": "База РФ"},
    {"name": "Форель филе (слабосоленая)", "brand": "", "barcode": None, "cal100": 185, "p100": 20.5, "f100": 11.2, "c100": 0.0, "pack_weight_g": 200, "piece_weight_g": None, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Треска филе (сырое)", "brand": "", "barcode": None, "cal100": 69, "p100": 16.0, "f100": 0.6, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13700, "source": "База РФ"},
    {"name": "Минтай филе (сырое)", "brand": "", "barcode": None, "cal100": 72, "p100": 15.9, "f100": 0.9, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13700, "source": "База РФ"},
    {"name": "Тунец консервированный в собственном соку", "brand": "", "barcode": None, "cal100": 96, "p100": 22.0, "f100": 0.8, "c100": 0.0, "pack_weight_g": 185, "piece_weight_g": None, "unit_label": "г", "popularity": 13800, "source": "База РФ"},
    {"name": "Креветки отварные очищенные", "brand": "", "barcode": None, "cal100": 95, "p100": 20.9, "f100": 1.1, "c100": 0.2, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13600, "source": "База РФ"},

    # --- КРУПЫ И МАКАРОНЫ (СУХИЕ И ВАРЕНЫЕ) ---
    {"name": "Гречка ядрица (сухая)", "brand": "", "barcode": None, "cal100": 313, "p100": 12.6, "f100": 3.3, "c100": 62.1, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14800, "source": "База РФ"},
    {"name": "Гречка отварная на воде (рассыпчатая)", "brand": "", "barcode": None, "cal100": 110, "p100": 4.2, "f100": 1.1, "c100": 21.3, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14900, "source": "База РФ"},
    {"name": "Рис белый длиннозерный (сухой)", "brand": "", "barcode": None, "cal100": 344, "p100": 6.7, "f100": 0.7, "c100": 78.9, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14800, "source": "База РФ"},
    {"name": "Рис белый отварной на воде", "brand": "", "barcode": None, "cal100": 128, "p100": 2.5, "f100": 0.3, "c100": 28.5, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14900, "source": "База РФ"},
    {"name": "Рис басмати (сухой)", "brand": "", "barcode": None, "cal100": 348, "p100": 8.0, "f100": 0.8, "c100": 77.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14300, "source": "База РФ"},
    {"name": "Рис басмати отварной", "brand": "", "barcode": None, "cal100": 121, "p100": 3.0, "f100": 0.4, "c100": 25.6, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14300, "source": "База РФ"},
    {"name": "Овсяные хлопья Геркулес (сухие)", "brand": "", "barcode": None, "cal100": 352, "p100": 12.3, "f100": 6.2, "c100": 61.8, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14700, "source": "База РФ"},
    {"name": "Овсяная каша на воде (без сахара)", "brand": "", "barcode": None, "cal100": 88, "p100": 3.0, "f100": 1.7, "c100": 15.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14500, "source": "База РФ"},
    {"name": "Макароны из твердых сортов (сухие)", "brand": "", "barcode": None, "cal100": 350, "p100": 12.5, "f100": 1.5, "c100": 71.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14600, "source": "База РФ"},
    {"name": "Макароны отварные (аль денте)", "brand": "", "barcode": None, "cal100": 140, "p100": 5.0, "f100": 0.6, "c100": 28.4, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14700, "source": "База РФ"},
    {"name": "Булгур (сухой)", "brand": "", "barcode": None, "cal100": 342, "p100": 12.3, "f100": 1.3, "c100": 75.9, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Булгур отварной", "brand": "", "barcode": None, "cal100": 114, "p100": 4.1, "f100": 0.4, "c100": 25.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Киноа (сухая)", "brand": "", "barcode": None, "cal100": 368, "p100": 14.1, "f100": 6.1, "c100": 64.2, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13700, "source": "База РФ"},
    {"name": "Киноа отварная", "brand": "", "barcode": None, "cal100": 120, "p100": 4.4, "f100": 1.9, "c100": 21.3, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13700, "source": "База РФ"},
    {"name": "Картофель (сырой)", "brand": "", "barcode": None, "cal100": 77, "p100": 2.0, "f100": 0.1, "c100": 16.3, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14200, "source": "База РФ"},
    {"name": "Картофель отварной / запеченный", "brand": "", "barcode": None, "cal100": 82, "p100": 2.0, "f100": 0.1, "c100": 17.8, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14200, "source": "База РФ"},

    # --- МОЛОЧКА ---
    {"name": "Творог обезжиренный 0%", "brand": "", "barcode": None, "cal100": 71, "p100": 16.5, "f100": 0.2, "c100": 1.3, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "уп", "popularity": 14600, "source": "База РФ"},
    {"name": "Творог 2%", "brand": "", "barcode": None, "cal100": 103, "p100": 18.0, "f100": 2.0, "c100": 3.3, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "уп", "popularity": 14500, "source": "База РФ"},
    {"name": "Творог 5%", "brand": "", "barcode": None, "cal100": 121, "p100": 16.0, "f100": 5.0, "c100": 3.0, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "уп", "popularity": 14900, "source": "База РФ"},
    {"name": "Творог 9%", "brand": "", "barcode": None, "cal100": 159, "p100": 16.0, "f100": 9.0, "c100": 3.0, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "уп", "popularity": 14400, "source": "База РФ"},
    {"name": "Творог мягкий 5% (в баночке)", "brand": "", "barcode": None, "cal100": 101, "p100": 9.0, "f100": 5.0, "c100": 4.2, "pack_weight_g": 170, "piece_weight_g": None, "unit_label": "уп", "popularity": 14100, "source": "База РФ"},
    {"name": "Молоко 1.5%", "brand": "", "barcode": None, "cal100": 44, "p100": 2.9, "f100": 1.5, "c100": 4.7, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14400, "source": "База РФ"},
    {"name": "Молоко 2.5%", "brand": "", "barcode": None, "cal100": 52, "p100": 2.9, "f100": 2.5, "c100": 4.7, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14800, "source": "База РФ"},
    {"name": "Молоко 3.2%", "brand": "", "barcode": None, "cal100": 59, "p100": 2.9, "f100": 3.2, "c100": 4.7, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14600, "source": "База РФ"},
    {"name": "Кефир 1%", "brand": "", "barcode": None, "cal100": 38, "p100": 3.0, "f100": 1.0, "c100": 4.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14000, "source": "База РФ"},
    {"name": "Кефир 2.5%", "brand": "", "barcode": None, "cal100": 50, "p100": 2.9, "f100": 2.5, "c100": 4.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14100, "source": "База РФ"},
    {"name": "Сметана 15%", "brand": "", "barcode": None, "cal100": 158, "p100": 2.6, "f100": 15.0, "c100": 3.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14500, "source": "База РФ"},
    {"name": "Сметана 20%", "brand": "", "barcode": None, "cal100": 204, "p100": 2.5, "f100": 20.0, "c100": 3.2, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14300, "source": "База РФ"},
    {"name": "Греческий йогурт натуральный 2%", "brand": "", "barcode": None, "cal100": 66, "p100": 8.0, "f100": 2.0, "c100": 4.2, "pack_weight_g": 140, "piece_weight_g": None, "unit_label": "уп", "popularity": 14400, "source": "База РФ"},
    {"name": "Сыр полутвердый 45% (Российский / Тильзитер)", "brand": "", "barcode": None, "cal100": 330, "p100": 24.0, "f100": 26.0, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14500, "source": "База РФ"},
    {"name": "Сыр Моцарелла (рассольный)", "brand": "", "barcode": None, "cal100": 245, "p100": 18.0, "f100": 18.0, "c100": 2.0, "pack_weight_g": 125, "piece_weight_g": None, "unit_label": "уп", "popularity": 14100, "source": "База РФ"},
    {"name": "Масло сливочное 82.5%", "brand": "", "barcode": None, "cal100": 748, "p100": 0.6, "f100": 82.5, "c100": 0.8, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "г", "popularity": 14300, "source": "База РФ"},
    {"name": "Масло оливковое / растительное", "brand": "", "barcode": None, "cal100": 899, "p100": 0.0, "f100": 99.9, "c100": 0.0, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14400, "source": "База РФ"},

    # --- ОВОЩИ И ФРУКТЫ ---
    {"name": "Банан (без кожуры)", "brand": "", "barcode": None, "cal100": 89, "p100": 1.1, "f100": 0.3, "c100": 22.8, "pack_weight_g": None, "piece_weight_g": 120, "unit_label": "шт", "popularity": 14900, "source": "База РФ"},
    {"name": "Яблоко (свежее)", "brand": "", "barcode": None, "cal100": 47, "p100": 0.4, "f100": 0.4, "c100": 11.8, "pack_weight_g": None, "piece_weight_g": 160, "unit_label": "шт", "popularity": 14800, "source": "База РФ"},
    {"name": "Апельсин", "brand": "", "barcode": None, "cal100": 47, "p100": 0.9, "f100": 0.1, "c100": 11.8, "pack_weight_g": None, "piece_weight_g": 150, "unit_label": "шт", "popularity": 14200, "source": "База РФ"},
    {"name": "Мандарин", "brand": "", "barcode": None, "cal100": 53, "p100": 0.8, "f100": 0.3, "c100": 13.3, "pack_weight_g": None, "piece_weight_g": 75, "unit_label": "шт", "popularity": 14200, "source": "База РФ"},
    {"name": "Киви", "brand": "", "barcode": None, "cal100": 61, "p100": 1.1, "f100": 0.5, "c100": 14.7, "pack_weight_g": None, "piece_weight_g": 75, "unit_label": "шт", "popularity": 13800, "source": "База РФ"},
    {"name": "Груша", "brand": "", "barcode": None, "cal100": 57, "p100": 0.4, "f100": 0.1, "c100": 15.2, "pack_weight_g": None, "piece_weight_g": 160, "unit_label": "шт", "popularity": 13800, "source": "База РФ"},
    {"name": "Авокадо (мякоть)", "brand": "", "barcode": None, "cal100": 160, "p100": 2.0, "f100": 14.7, "c100": 1.8, "pack_weight_g": None, "piece_weight_g": 140, "unit_label": "шт", "popularity": 14100, "source": "База РФ"},
    {"name": "Огурец свежий", "brand": "", "barcode": None, "cal100": 15, "p100": 0.8, "f100": 0.1, "c100": 2.8, "pack_weight_g": None, "piece_weight_g": 110, "unit_label": "шт", "popularity": 14700, "source": "База РФ"},
    {"name": "Помидор свежий (томат)", "brand": "", "barcode": None, "cal100": 20, "p100": 1.1, "f100": 0.2, "c100": 3.7, "pack_weight_g": None, "piece_weight_g": 120, "unit_label": "шт", "popularity": 14700, "source": "База РФ"},
    {"name": "Перец болгарский сладкий", "brand": "", "barcode": None, "cal100": 27, "p100": 1.3, "f100": 0.1, "c100": 5.3, "pack_weight_g": None, "piece_weight_g": 140, "unit_label": "шт", "popularity": 14100, "source": "База РФ"},
    {"name": "Брокколи", "brand": "", "barcode": None, "cal100": 34, "p100": 2.8, "f100": 0.4, "c100": 6.6, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 14000, "source": "База РФ"},
    {"name": "Капуста белокочанная", "brand": "", "barcode": None, "cal100": 28, "p100": 1.8, "f100": 0.1, "c100": 4.7, "pack_weight_g": None, "piece_weight_g": None, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Морковь", "brand": "", "barcode": None, "cal100": 35, "p100": 1.3, "f100": 0.1, "c100": 6.9, "pack_weight_g": None, "piece_weight_g": 90, "unit_label": "г", "popularity": 13900, "source": "База РФ"},
    {"name": "Лук репчатый", "brand": "", "barcode": None, "cal100": 41, "p100": 1.4, "f100": 0.2, "c100": 8.2, "pack_weight_g": None, "piece_weight_g": 80, "unit_label": "г", "popularity": 13900, "source": "База РФ"},

    # --- ПОПУЛЯРНЫЕ БРЕНДОВЫЕ СНЕКИ И ПРОДУКТЫ РФ (С ЧЕТКИМ РАЗДЕЛЕНИЕМ pack_weight_g И piece_weight_g) ---
    # Барни (бисквит 30г/шт, коробка 150г = 5 шт)
    {"name": "Медвежонок Барни бисквитное пирожное с шоколадной начинкой", "brand": "Барни", "barcode": "4600375913798", "cal100": 397, "p100": 6.0, "f100": 15.0, "c100": 60.0, "pack_weight_g": 150, "piece_weight_g": 30, "unit_label": "шт", "popularity": 16000, "source": "Бренд РФ"},
    {"name": "Медвежонок Барни бисквитное пирожное с шоколадной начинкой (5 шт)", "brand": "Барни", "barcode": "7622210371744", "cal100": 397, "p100": 6.0, "f100": 15.0, "c100": 60.0, "pack_weight_g": 150, "piece_weight_g": 30, "unit_label": "шт", "popularity": 15800, "source": "Бренд РФ"},
    {"name": "Медвежонок Барни бисквитное пирожное с молочной начинкой", "brand": "Барни", "barcode": "7622210336729", "cal100": 405, "p100": 5.9, "f100": 16.0, "c100": 59.0, "pack_weight_g": 150, "piece_weight_g": 30, "unit_label": "шт", "popularity": 15500, "source": "Бренд РФ"},
    {"name": "Медвежонок Барни бисквитное пирожное с бананово-йогуртовой начинкой", "brand": "Барни", "barcode": "7622210489425", "cal100": 395, "p100": 5.6, "f100": 15.0, "c100": 60.0, "pack_weight_g": 150, "piece_weight_g": 30, "unit_label": "шт", "popularity": 15200, "source": "Бренд РФ"},
    {"name": "Медвежонок Барни бисквитное пирожное с вареной сгущенкой", "brand": "Барни", "barcode": "7622210657893", "cal100": 402, "p100": 6.0, "f100": 15.5, "c100": 60.0, "pack_weight_g": 150, "piece_weight_g": 30, "unit_label": "шт", "popularity": 15100, "source": "Бренд РФ"},

    # Dr. Korner (пачка 90–100г, piece_weight_g НЕ задается принудительно если не знаешь 1 хлебец, либо чистая упаковка 100г)
    {"name": "Dr. Korner Хлебцы 7 злаков", "brand": "Dr. Korner", "barcode": "4607065710101", "cal100": 310, "p100": 10.0, "f100": 2.5, "c100": 62.0, "pack_weight_g": 100, "piece_weight_g": None, "unit_label": "уп", "popularity": 16000, "source": "Бренд РФ"},
    {"name": "Dr. Korner Хлебцы гречневые с витаминами", "brand": "Dr. Korner", "barcode": "4607065710149", "cal100": 310, "p100": 11.0, "f100": 2.5, "c100": 60.0, "pack_weight_g": 100, "piece_weight_g": None, "unit_label": "уп", "popularity": 15600, "source": "Бренд РФ"},
    {"name": "Dr. Korner Хлебцы кукурузно-рисовые клюква", "brand": "Dr. Korner", "barcode": "4607065715175", "cal100": 320, "p100": 6.5, "f100": 2.0, "c100": 68.0, "pack_weight_g": 100, "piece_weight_g": None, "unit_label": "уп", "popularity": 15500, "source": "Бренд РФ"},
    {"name": "Dr. Korner Хлебцы кукурузно-рисовые карамельные", "brand": "Dr. Korner", "barcode": "4607065715069", "cal100": 340, "p100": 6.0, "f100": 2.0, "c100": 75.0, "pack_weight_g": 90, "piece_weight_g": None, "unit_label": "уп", "popularity": 15500, "source": "Бренд РФ"},
    {"name": "Dr. Korner Хлебцы рисовые с сыром", "brand": "Dr. Korner", "barcode": "4607065715250", "cal100": 350, "p100": 8.0, "f100": 3.5, "c100": 71.0, "pack_weight_g": 90, "piece_weight_g": None, "unit_label": "уп", "popularity": 15400, "source": "Бренд РФ"},

    # Пестравский
    {"name": "Коктейль протеиновый Пестравский Let's Go 0%", "brand": "Пестравский", "barcode": "4630288090699", "cal100": 43, "p100": 6.0, "f100": 0.0, "c100": 4.8, "pack_weight_g": 500, "piece_weight_g": None, "unit_label": "уп", "popularity": 15900, "source": "Бренд РФ"},
    {"name": "Молоко Пестравское питьевое 2.5%", "brand": "Пестравский", "barcode": "4607021041010", "cal100": 52, "p100": 2.9, "f100": 2.5, "c100": 4.7, "pack_weight_g": 900, "piece_weight_g": None, "unit_label": "г", "popularity": 15200, "source": "Бренд РФ"},
    {"name": "Молоко Пестравское питьевое 3.2%", "brand": "Пестравский", "barcode": "4607021041027", "cal100": 59, "p100": 2.9, "f100": 3.2, "c100": 4.7, "pack_weight_g": 900, "piece_weight_g": None, "unit_label": "г", "popularity": 15100, "source": "Бренд РФ"},
    {"name": "Творог Пестравский 5%", "brand": "Пестравский", "barcode": "4607021041157", "cal100": 121, "p100": 16.0, "f100": 5.0, "c100": 3.0, "pack_weight_g": 180, "piece_weight_g": None, "unit_label": "уп", "popularity": 15100, "source": "Бренд РФ"},
    {"name": "Сметана Пестравская 15%", "brand": "Пестравский", "barcode": "4607021041201", "cal100": 158, "p100": 2.6, "f100": 15.0, "c100": 3.0, "pack_weight_g": 300, "piece_weight_g": None, "unit_label": "г", "popularity": 15000, "source": "Бренд РФ"},
    {"name": "Сметана Пестравская 20%", "brand": "Пестравский", "barcode": "4607021041218", "cal100": 204, "p100": 2.5, "f100": 20.0, "c100": 3.2, "pack_weight_g": 300, "piece_weight_g": None, "unit_label": "г", "popularity": 14900, "source": "Бренд РФ"},

    # Протеиновые снеки / молочные хиты РФ
    {"name": "Напиток Exponenta High-Pro 30г белка", "brand": "Exponenta", "barcode": "4810268047312", "cal100": 60, "p100": 12.0, "f100": 0.0, "c100": 2.5, "pack_weight_g": 250, "piece_weight_g": None, "unit_label": "уп", "popularity": 15800, "source": "Бренд РФ"},
    {"name": "Батончик Bombbar протеиновый (в ассортименте)", "brand": "Bombbar", "barcode": "4670033050016", "cal100": 267, "p100": 33.3, "f100": 8.0, "c100": 5.0, "pack_weight_g": 60, "piece_weight_g": 60, "unit_label": "шт", "popularity": 15500, "source": "Бренд РФ"},
    {"name": "Печенье Bombbar неглазированное", "brand": "Bombbar", "barcode": "4670033051013", "cal100": 270, "p100": 25.0, "f100": 10.5, "c100": 12.5, "pack_weight_g": 40, "piece_weight_g": 40, "unit_label": "шт", "popularity": 15200, "source": "Бренд РФ"},
    {"name": "Батончик Snaq Fabriq Snaqer арахис-карамель", "brand": "Snaq Fabriq", "barcode": "4670033055011", "cal100": 384, "p100": 20.0, "f100": 24.0, "c100": 14.0, "pack_weight_g": 50, "piece_weight_g": 50, "unit_label": "шт", "popularity": 15200, "source": "Бренд РФ"},
    {"name": "Йогурт Epica натуральный 4.8%", "brand": "Epica", "barcode": "4607084355017", "cal100": 120, "p100": 5.7, "f100": 4.8, "c100": 13.5, "pack_weight_g": 130, "piece_weight_g": None, "unit_label": "уп", "popularity": 15100, "source": "Бренд РФ"},
    {"name": "Йогурт греческий Teos 2% без добавок", "brand": "Савушкин", "barcode": "4810268045509", "cal100": 66, "p100": 8.0, "f100": 2.0, "c100": 4.0, "pack_weight_g": 140, "piece_weight_g": None, "unit_label": "уп", "popularity": 15100, "source": "Бренд РФ"},
    {"name": "Батончик Snickers Лесной орех", "brand": "Snickers", "barcode": "5000159439480", "cal100": 506, "p100": 8.1, "f100": 27.9, "c100": 56.0, "pack_weight_g": 81, "piece_weight_g": 40.5, "unit_label": "шт", "popularity": 15000, "source": "Бренд РФ"},
    {"name": "Вафли Яшкино Глазированные с орешками", "brand": "Яшкино", "barcode": "4607065585161", "cal100": 520, "p100": 8.0, "f100": 28.0, "c100": 56.0, "pack_weight_g": 200, "piece_weight_g": 40, "unit_label": "шт", "popularity": 15000, "source": "Бренд РФ"},
    {"name": "Шоколад молочный Dar-U", "brand": "Dar-U", "barcode": "4631141137636", "cal100": 550, "p100": 6.5, "f100": 34.0, "c100": 53.0, "pack_weight_g": 90, "piece_weight_g": 12, "unit_label": "шт", "popularity": 14500, "source": "Бренд РФ"},
]


def make_ssl_context() -> ssl.SSLContext:
    mac_pem = "/etc/ssl/cert.pem"
    if os.path.exists(mac_pem):
        return ssl.create_default_context(cafile=mac_pem)
    return ssl.create_default_context()


def normalize_search_text(text: str) -> str:
    if not text:
        return ""
    s = html.unescape(text).lower().replace("ё", "е")
    s = NON_ALNUM_RE.sub(" ", s)
    return MULTI_SPACE_RE.sub(" ", s).strip()


def clean_barcode(raw: str) -> Optional[str]:
    digits = re.sub(r"\D", "", str(raw or ""))
    if 8 <= len(digits) <= 14:
        return digits
    return None


def parse_grams_from_text(raw: str) -> Optional[float]:
    if not raw or not isinstance(raw, str):
        return None
    m = re.search(r"(\d+(?:[.,]\d+)?)\s*(кг|kg|мл|ml|г|g|л|l)(?=$|[^a-zA-Zа-яА-ЯёЁ])", raw, re.IGNORECASE)
    if not m:
        return None
    try:
        val = float(m.group(1).replace(",", "."))
    except ValueError:
        return None
    if val <= 0:
        return None
    unit = m.group(2).lower()
    if unit in ("кг", "kg", "л", "l"):
        val *= 1000.0
    if 5.0 <= val <= 5000.0:
        return round(val, 1)
    return None


def parse_piece_weight_from_serving(name: str, brand: str, serving_size: str, serving_qty: str, pack_weight_g: Optional[float]) -> Optional[float]:
    combined_name = f"{brand} {name}".strip()
    # Extract piece weight ONLY if serving explicitly denotes 1 item/piece (e.g. "1 шт (30 г)", "1 пирожное 30г")
    srv_val: Optional[float] = None
    if serving_size:
        m_piece = re.search(
            r"(?:1\s*(?:шт|штук|пирожное|бисквит|печенье|хлебец|батончик|сырок|конфета|яйцо|кусочек|piece|bar|unit)[^0-9]{0,12})(\d+(?:[.,]\d+)?)\s*(?:г|g|мл|ml)\b",
            serving_size,
            re.IGNORECASE,
        )
        if not m_piece:
            m_piece = re.search(
                r"(\d+(?:[.,]\d+)?)\s*(?:г|g)\s*\(\s*1\s*(?:шт|пирожное|бисквит|печенье|хлебец|батончик|сырок|конфета)\b",
                serving_size,
                re.IGNORECASE,
            )
        if m_piece:
            try:
                v = float(m_piece.group(1).replace(",", "."))
                if 3.0 <= v <= 200.0:
                    srv_val = round(v, 1)
            except ValueError:
                pass

    if srv_val is not None:
        # Never allow equal pack_weight_g >= 80 unless genuinely single-pack bar/item
        if pack_weight_g and abs(srv_val - pack_weight_g) < 1.5 and pack_weight_g >= 80:
            if SINGLE_PACK_ITEM_RE.search(combined_name) and pack_weight_g <= 120 and not re.search(r"барни|barni", combined_name, re.IGNORECASE):
                return srv_val
            return None
        return srv_val

    # Genuine single-pack items (e.g. 60g protein bar, 45g glazed curd bar)
    if pack_weight_g and 15.0 <= pack_weight_g <= 110.0:
        if SINGLE_PACK_ITEM_RE.search(combined_name) and not MULTI_OR_BULK_RE.search(combined_name) and not re.search(r"барни|barni", combined_name, re.IGNORECASE):
            return round(pack_weight_g, 1)

    return None


def safe_float(val: Any) -> Optional[float]:
    if val is None:
        return None
    s = str(val).strip()
    if not s:
        return None
    try:
        num = float(s.replace(",", "."))
        if num != num:  # NaN
            return None
        return num
    except ValueError:
        return None


def is_valid_macros(name: str, cal100: Optional[float], p100: Optional[float], f100: Optional[float], c100: Optional[float]) -> Optional[Tuple[float, float, float, float]]:
    if p100 is None and f100 is None and c100 is None:
        return None
    p = max(0.0, round(p100 or 0.0, 1))
    f = max(0.0, round(f100 or 0.0, 1))
    c = max(0.0, round(c100 or 0.0, 1))

    if p > 100.0 or f > 100.0 or c > 100.0 or (p + f + c) > 105.0:
        return None

    atwater = 4.0 * p + 9.0 * f + 4.0 * c
    cal = cal100
    if cal is None or cal < 0:
        if atwater >= 5.0:
            cal = round(atwater, 1)
        else:
            return None
    else:
        cal = round(cal, 1)

    if cal == 0.0 and atwater >= 5.0:
        cal = round(atwater, 1)

    if cal < 0.0 or cal > 950.0:
        return None

    is_zero = (cal <= 5.0 and p <= 0.5 and f <= 0.5 and c <= 0.5)
    if is_zero and not ZERO_CAL_DRINK_RE.search(name):
        return None

    if abs(cal - atwater) > 120.0:
        return None

    # Reject obvious crowd typo where 1 cookie/bar calories (< 230 kcal) were entered into 100g field
    if DRY_BAKERY_HIGH_CAL_RE.search(name) and cal < 230.0:
        return None

    return (cal, p, f, c)


_LAT_DIGRAPHS = (
    ("shch", "щ"), ("sch", "ш"), ("ch", "ч"), ("sh", "ш"), ("zh", "ж"),
    ("kh", "х"), ("ts", "ц"), ("ya", "я"), ("yu", "ю"), ("yo", "е"),
    ("ph", "ф"), ("th", "т"), ("ck", "к"), ("qu", "кв"),
)
_LAT_SINGLE = str.maketrans({
    "a": "а", "b": "б", "c": "к", "d": "д", "e": "е", "f": "ф", "g": "г",
    "h": "х", "i": "и", "j": "дж", "k": "к", "l": "л", "m": "м", "n": "н",
    "o": "о", "p": "п", "q": "к", "r": "р", "s": "с", "t": "т", "u": "у",
    "v": "в", "w": "в", "x": "кс", "y": "и", "z": "з",
})
_RU_TO_LAT_MAP = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ж": "zh",
    "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n",
    "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f",
    "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch", "ъ": "",
    "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
}


def translit_lat_to_ru(text: str) -> str:
    s = text.lower()
    for src, dst in _LAT_DIGRAPHS:
        s = s.replace(src, dst)
    return s.translate(_LAT_SINGLE)


def translit_ru_to_lat(text: str) -> str:
    return "".join(_RU_TO_LAT_MAP.get(ch, ch) for ch in text.lower())


def collapse_doubles(text: str) -> str:
    return DOUBLE_CHAR_RE.sub(r"\1", text)


def enrich_search_norm(name: str, brand: str, extra_keywords: List[str] = None) -> str:
    parts = [brand, name]
    if extra_keywords:
        parts.extend(extra_keywords)
    base = normalize_search_text(" ".join(parts))
    extra_tokens: List[str] = []

    for needle, alias in BRAND_ALIASES:
        if needle in base:
            extra_tokens.append(alias)

    # Universal bidirectional phonetic brand/token indexing (e.g. barilla <-> барилла/барила)
    brand_norm = normalize_search_text(brand)
    for tok in base.split():
        if len(tok) < 3 or tok.isdigit():
            continue
        collapsed = collapse_doubles(tok)
        if collapsed != tok and len(collapsed) >= 3:
            extra_tokens.append(collapsed)
        if LATIN_RE.search(tok):
            ru_form = translit_lat_to_ru(tok)
            if len(ru_form) >= 3:
                extra_tokens.append(ru_form)
                ru_col = collapse_doubles(ru_form)
                if ru_col != ru_form and len(ru_col) >= 3:
                    extra_tokens.append(ru_col)
        elif brand_norm and tok in brand_norm.split() and CYRILLIC_RE.search(tok):
            lat_form = translit_ru_to_lat(tok)
            if len(lat_form) >= 3:
                extra_tokens.append(lat_form)

    if extra_tokens:
        deduped = list(dict.fromkeys(base.split() + normalize_search_text(" ".join(extra_tokens)).split()))
        return " ".join(deduped)
    return base


def extract_curated_from_index_html() -> List[Dict[str, Any]]:
    if not INDEX_HTML_PATH.exists():
        return []
    text = INDEX_HTML_PATH.read_text(encoding="utf-8", errors="replace")
    results: List[Dict[str, Any]] = []

    # Parse window.LOCAL_FOOD_DB = [ ... ];
    m = re.search(r"window\.LOCAL_FOOD_DB\s*=\s*(\[.*?\n\s*\]);", text, re.DOTALL)
    if m:
        try:
            items = json.loads(m.group(1))
            for it in items:
                name = str(it.get("name") or "").strip()
                if not name:
                    continue
                cal = safe_float(it.get("cal"))
                p = safe_float(it.get("p")) or 0.0
                f = safe_float(it.get("f")) or 0.0
                c = safe_float(it.get("c")) or 0.0
                macros = is_valid_macros(name, cal, p, f, c)
                if not macros:
                    continue
                unit_w = safe_float(it.get("unitWeight"))
                piece_w = safe_float(it.get("pieceWeight")) or safe_float(it.get("standardUnitWeight"))
                is_piece = bool(it.get("isPiece"))
                pkg_w = safe_float(it.get("packageNetWeight"))

                # Clean separation: only set piece_weight_g when genuinely piece-based & not bulk
                final_piece = None
                final_pack = pkg_w
                if is_piece and piece_w and not MULTI_OR_BULK_RE.search(name):
                    final_piece = round(piece_w, 1)
                elif is_piece and unit_w and unit_w <= 180 and not MULTI_OR_BULK_RE.search(name):
                    final_piece = round(unit_w, 1)

                if not final_pack and unit_w and unit_w >= 80 and (final_piece is None or abs(unit_w - final_piece) > 2):
                    if MULTI_OR_BULK_RE.search(name) or unit_w >= 120:
                        final_pack = round(unit_w, 1)

                unit_label = "шт" if final_piece else ("уп" if final_pack else "г")
                results.append({
                    "name": name,
                    "brand": str(it.get("brand") or "").strip(),
                    "barcode": clean_barcode(it.get("barcode") or ""),
                    "cal100": macros[0],
                    "p100": macros[1],
                    "f100": macros[2],
                    "c100": macros[3],
                    "pack_weight_g": final_pack,
                    "piece_weight_g": final_piece,
                    "unit_label": unit_label,
                    "popularity": 12000,
                    "source": "Локальная база",
                    "keywords": it.get("keywords") or [],
                })
        except Exception as exc:
            print(f"Warning: failed parsing LOCAL_FOOD_DB: {exc}", file=sys.stderr)

    return results


def is_ru_or_cis_row(code: str, countries: str, name: str, brand: str) -> Tuple[bool, int]:
    """Returns (keep, base_popularity_bonus)."""
    bonus = 0
    c_lower = countries.lower()
    is_ru_country = any(k in c_lower for k in ("russia", "россия", "russian", "ru:", "belarus", "беларусь", "kazakhstan", "казахстан"))
    is_ru_prefix = bool(code and (code.startswith(("460", "461", "462", "463", "464", "465", "466", "467", "468", "469")) or code.startswith(("481", "487"))))
    has_cyrillic = bool(CYRILLIC_RE.search(name) or CYRILLIC_RE.search(brand))
    nb = f"{brand} {name}".lower()
    has_ru_brand = any(kw in nb for kw in RU_BRAND_KEYWORDS)

    if not (is_ru_country or is_ru_prefix or has_cyrillic or has_ru_brand):
        return (False, 0)

    # Keep Russian/CIS products, Cyrillic items, known retail brands, and any branded item sold in Russia
    if not has_cyrillic and not is_ru_prefix and not has_ru_brand and not (is_ru_country and len(brand) >= 2):
        return (False, 0)

    if is_ru_country:
        bonus += 400
    if is_ru_prefix:
        bonus += 500
    if has_cyrillic:
        bonus += 600
    if CYRILLIC_RE.search(name):
        bonus += 300
    if has_ru_brand:
        bonus += 500
    return (True, bonus)


def clean_brand_value(raw_brands: Any) -> str:
    if isinstance(raw_brands, list):
        raw = str(raw_brands[0] or "") if raw_brands else ""
    else:
        raw = str(raw_brands or "").split(",")[0]
    raw = html.unescape(raw).strip()
    if not raw:
        return ""
    was_tag = bool(re.match(r"^[a-z]{2,3}:", raw, re.IGNORECASE))
    raw = re.sub(r"^[a-z]{2,3}:", "", raw, flags=re.IGNORECASE).strip()
    if was_tag and "-" in raw and " " not in raw:
        raw = raw.replace("-", " ")
    raw = MULTI_SPACE_RE.sub(" ", raw).strip()
    if raw and raw == raw.lower():
        raw = raw.title()
    return raw[:60]


def fetch_searchalicious_page(
    query: str,
    page: int,
    page_size: int,
    sort_by: Optional[str],
    ctx: ssl.SSLContext,
    langs: Optional[str] = None,
) -> List[Dict[str, Any]]:
    params: Dict[str, Any] = {
        "q": query,
        "page_size": page_size,
        "page": page,
        "fields": SEARCH_FIELDS,
    }
    if langs:
        params["langs"] = langs
    if sort_by:
        params["sort_by"] = sort_by
    url = f"{SEARCHALICIOUS_URL}?{urllib.parse.urlencode(params)}"
    for attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "FormApp/3.4 (offline-ru-db-builder)"})
            with urllib.request.urlopen(req, timeout=15, context=ctx) as resp:
                data = json.loads(resp.read().decode("utf-8", errors="replace"))
                hits = data.get("hits")
                return hits if isinstance(hits, list) else []
        except Exception as exc:
            if attempt == 2:
                print(f"  Warning shard q={query!r} p={page} failed: {exc}", file=sys.stderr)
                return []
            time.sleep(0.6 * (attempt + 1))
    return []


def harvest_off_russia_searchalicious(cache_path: str, refresh: bool = False) -> List[Dict[str, Any]]:
    if not refresh and os.path.exists(cache_path) and os.path.getsize(cache_path) > 50_000:
        print(f"Using cached OFF Russia JSONL: {cache_path}")
        cached = []
        with open(cache_path, "r", encoding="utf-8") as fh:
            for line in fh:
                if line.strip():
                    cached.append(json.loads(line))
        print(f"Loaded {len(cached)} cached candidate rows.")
        return cached

    print(f"Harvesting OpenFoodFacts Russia & Retail Brands dataset via Search-a-licious ({SEARCHALICIOUS_URL}) ...")
    t0 = time.time()
    ctx = make_ssl_context()

    # Elasticsearch caps page * page_size <= 10000
    shards: List[Tuple[str, Optional[str], int, int]] = [
        ('countries:"en:russia"', "-unique_scans_n", 500, 20),
        ('countries:"en:russia"', "-completeness", 500, 12),
        ('countries:"en:belarus"', "-unique_scans_n", 500, 6),
        ('countries:"en:kazakhstan"', "-unique_scans_n", 500, 4),
        ('code:460*', "-unique_scans_n", 500, 12),
        ('code:4600*', "-unique_scans_n", 500, 10),
        ('code:4601*', "-unique_scans_n", 500, 8),
        ('code:4602*', "-unique_scans_n", 500, 8),
        ('code:4603*', "-unique_scans_n", 500, 8),
        ('code:4604*', "-unique_scans_n", 500, 8),
        ('code:4605*', "-unique_scans_n", 500, 8),
        ('code:4606*', "-unique_scans_n", 500, 8),
        ('code:4607*', "-unique_scans_n", 500, 12),
        ('code:46070*', "-unique_scans_n", 500, 10),
        ('code:46071*', "-unique_scans_n", 500, 5),
        ('code:46072*', "-unique_scans_n", 500, 3),
        ('code:46073*', "-unique_scans_n", 500, 3),
        ('code:46074*', "-unique_scans_n", 500, 3),
        ('code:46075*', "-unique_scans_n", 500, 3),
        ('code:46076*', "-unique_scans_n", 500, 3),
        ('code:46077*', "-unique_scans_n", 500, 3),
        ('code:46078*', "-unique_scans_n", 500, 3),
        ('code:46079*', "-unique_scans_n", 500, 3),
        ('code:4608*', "-unique_scans_n", 500, 8),
        ('code:4609*', "-unique_scans_n", 500, 8),
        ('code:461*', "-unique_scans_n", 500, 10),
        ('code:462*', "-unique_scans_n", 500, 10),
        ('code:463*', "-unique_scans_n", 500, 10),
        ('code:464*', "-unique_scans_n", 500, 10),
        ('code:465*', "-unique_scans_n", 500, 10),
        ('code:466*', "-unique_scans_n", 500, 10),
        ('code:467*', "-unique_scans_n", 500, 10),
        ('code:468*', "-unique_scans_n", 500, 10),
        ('code:469*', "-unique_scans_n", 500, 10),
        ('code:481*', "-unique_scans_n", 500, 10),
        ('code:4620*', "-unique_scans_n", 500, 8),
        ('code:4630*', "-unique_scans_n", 500, 8),
        ('code:4640*', "-unique_scans_n", 500, 8),
        ('code:4650*', "-unique_scans_n", 500, 8),
        ('code:4660*', "-unique_scans_n", 500, 8),
        ('code:4670*', "-unique_scans_n", 500, 8),
        ('code:4680*', "-unique_scans_n", 500, 8),
        ('code:4690*', "-unique_scans_n", 500, 8),
        ('code:4610*', "-unique_scans_n", 500, 6),
        ('code:4612*', "-unique_scans_n", 500, 4),
        ('code:4627*', "-unique_scans_n", 500, 4),
        ('code:4631*', "-unique_scans_n", 500, 6),
        ('code:46500*', "-unique_scans_n", 500, 6),
        ('code:46501*', "-unique_scans_n", 500, 6),
        ('code:46502*', "-unique_scans_n", 500, 6),
        ('code:46600*', "-unique_scans_n", 500, 6),
        ('code:46601*', "-unique_scans_n", 500, 6),
        ('code:46800*', "-unique_scans_n", 500, 6),
        ('code:46902*', "-unique_scans_n", 500, 6),
        ('code:46903*', "-unique_scans_n", 500, 6),
        ('code:46905*', "-unique_scans_n", 500, 6),
        ('code:807680*', "-unique_scans_n", 250, 3),
    ]

    brand_shards = [
        "brands:barilla", "brands:bonduelle", "brands:hochland", "brands:almette",
        "brands:president", "brands:alpro", "brands:danone", "brands:ehrmann",
        "brands:ritter-sport", "brands:milka", "brands:alpen-gold", "brands:kinder",
        "brands:ferrero", "brands:nutella", "brands:raffaello", "brands:oreo",
        "brands:belvita", "brands:pringles", "brands:lays", "brands:heinz",
        "brands:calve", "brands:kikkoman", "brands:santa-maria", "brands:kotanyi",
        "brands:de-cecco", "brands:borges", "brands:mutti", "brands:dr-oetker",
        "brands:haribo", "brands:schogetten", "brands:snickers", "brands:mars",
        "brands:twix", "brands:bounty", "brands:kitkat", "brands:red-bull",
        "brands:monster", "brands:nescafe", "brands:jacobs", "brands:lavazza",
        "brands:paulig", "brands:makfa", "brands:bombbar", "brands:chikalab",
        "brands:epica", "brands:exponenta", "brands:parmalat", "brands:galbani",
    ]
    for bq in brand_shards:
        shards.append((bq, "-unique_scans_n", 250, 2))

    keyword_shards = [
        "барни", "korner", "хлебцы", "пестравский", "bombbar", "snaq", "chikalab",
        "exponenta", "вкусвилл", "самокат", "простоквашино", "савушкин", "мираторг",
        "петелинка", "индилайт", "epica", "teos", "яшкино", "бабаевский", "макфа",
        "увелка", "мистраль", "националь", "щебекинские", "ростагрокомплекс", "александров",
        "эконива", "вкуснотеево", "свитлогорье", "коровка из кореновки", "брест-литовск",
        "тысяча озер", "ламбер", "санта бремор", "русское море", "vici", "дымов",
        "черкизово", "вязанка", "папа может", "останкино", "велком", "сибирская коллекция",
        "ермолино", "горячая штучка", "сытоедов", "4 сезона", "дядя ваня", "пиканта",
        "махеев", "слобода", "любятово", "юбилейное", "хлебный спас", "коломенское",
        "красный октябрь", "рот фронт", "аленка", "коркунов", "белевская пастила",
        "добрый", "сады придонья", "черноголовка", "святой источник", "боржоми", "ессентуки",
        "protein rex", "fitnesshock", "bionova", "немолоко", "nemoloko", "sen soy",
        "творог", "кефир", "молоко", "сырок", "йогурт", "сыр", "колбаса", "ветчина",
        "хлеб", "лаваш", "тортилья", "печенье", "вафли", "пряники", "круассан",
        "мороженое", "шоколад", "батончик", "гречка", "рис", "макароны", "спагетти", "паста",
        "булгур", "кускус", "чечевица", "нут", "фасоль", "горошек", "кукуруза",
        "сметана", "ряженка", "сливки", "масло", "сосиски", "сардельки", "пельмени", "вареники",
        "котлеты", "наггетсы", "блины", "сырники", "рыба", "лосось", "форель", "тунец", "сельдь",
        "креветки", "курица", "индейка", "говядина", "свинина", "фарш", "яйцо",
        "овсянка", "хлопья", "мюсли", "гранола", "каша", "чипсы", "сухарики", "попкорн",
        "орехи", "миндаль", "фундук", "кешью", "фисташки", "грецкий орех", "арахис", "паста арахисовая",
        "семечки", "сок", "морс", "квас", "чай", "кофе", "какао", "соус", "песто", "майонез",
        "кетчуп", "горчица", "хумус", "паштет", "икра", "конфеты", "зефир", "мармелад", "халва",
        "джинн", "от мартина", "бабкины семечки", "первый вкус", "чебаркуль", "ирбитское",
        "село зеленое", "стародворье", "слово мясника", "бульмени", "чебупели", "славянка",
        "акконд", "добрый кола", "эвервесс", "фрутмотив",
    ]
    for kw in keyword_shards:
        shards.append((kw, "-unique_scans_n", 250, 2))

    raw_hits: List[Dict[str, Any]] = []

    def fetch_shard(spec: Tuple[str, Optional[str], int, int]) -> Tuple[str, List[Dict[str, Any]]]:
        q, sort_by, ps, max_pages = spec
        collected: List[Dict[str, Any]] = []
        for p in range(1, max_pages + 1):
            hits = fetch_searchalicious_page(q, p, ps, sort_by, ctx, langs=None)
            if not hits:
                break
            collected.extend(hits)
            if len(hits) < ps:
                break
        return (q, collected)

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        futures = [pool.submit(fetch_shard, s) for s in shards]
        for idx, fut in enumerate(concurrent.futures.as_completed(futures), 1):
            q, shard_hits = fut.result()
            raw_hits.extend(shard_hits)
            if idx % 20 == 0 or idx == len(shards):
                print(f"  ...completed {idx}/{len(shards)} shards ({len(raw_hits):,} raw hits in {time.time() - t0:.1f}s)")

    kept: List[Dict[str, Any]] = []
    for hit in raw_hits:
        raw_name = html.unescape(str(hit.get("product_name_ru") or hit.get("product_name") or "")).strip()
        gen_name = html.unescape(str(hit.get("generic_name_ru") or hit.get("generic_name") or "")).strip()
        brand = clean_brand_value(hit.get("brands"))
        if brand and raw_name.lower() == brand.lower() and gen_name:
            raw_name = f"{brand} {gen_name}".strip()
        if len(raw_name) < 2 or raw_name.isdigit():
            continue
        if brand and normalize_search_text(raw_name) == normalize_search_text(brand):
            # Skip nameless placeholder entries where product_name is literally only the brand name
            continue
        code = clean_barcode(hit.get("code") or "") or ""

        ct_val = hit.get("countries_tags") or []
        countries = " ".join(str(x) for x in ct_val) if isinstance(ct_val, list) else str(ct_val)
        keep, pop_bonus = is_ru_or_cis_row(code, countries, raw_name, brand)
        if not keep:
            continue

        nut = hit.get("nutriments") or {}
        if not isinstance(nut, dict):
            continue
        cal_val = safe_float(nut.get("energy-kcal_100g"))
        if cal_val is None:
            kj_val = safe_float(nut.get("energy_100g"))
            if kj_val is not None and kj_val > 0:
                cal_val = kj_val / 4.184
        p_val = safe_float(nut.get("proteins_100g"))
        f_val = safe_float(nut.get("fat_100g"))
        c_val = safe_float(nut.get("carbohydrates_100g"))

        macros = is_valid_macros(f"{brand} {raw_name}", cal_val, p_val, f_val, c_val)
        if not macros:
            continue

        qty_raw = str(hit.get("quantity") or "")
        prod_qty = safe_float(hit.get("product_quantity"))
        pack_w = parse_grams_from_text(qty_raw)
        if pack_w is None and prod_qty and 5.0 <= prod_qty <= 5000.0:
            pack_w = round(prod_qty, 1)

        srv_raw = str(hit.get("serving_size") or "")
        srv_qty_raw = str(hit.get("serving_quantity") or "")
        piece_w = parse_piece_weight_from_serving(raw_name, brand, srv_raw, srv_qty_raw, pack_w)

        if MULTI_OR_BULK_RE.search(f"{brand} {raw_name}") and piece_w and pack_w and abs(piece_w - pack_w) < 1.5:
            piece_w = None

        scans = safe_float(hit.get("unique_scans_n")) or 0.0
        comp = safe_float(hit.get("completeness")) or 0.0
        popularity = int(pop_bonus + min(scans, 500.0) * 15 + comp * 100 + (80 if pack_w else 0) + (50 if code else 0))

        unit_label = "шт" if piece_w else ("уп" if pack_w else "г")
        clean_name = MULTI_SPACE_RE.sub(" ", raw_name).strip()
        if len(clean_name) > 120:
            clean_name = clean_name[:120].rsplit(" ", 1)[0].strip()

        kept.append({
            "name": clean_name,
            "brand": brand,
            "barcode": code or None,
            "cal100": macros[0],
            "p100": macros[1],
            "f100": macros[2],
            "c100": macros[3],
            "pack_weight_g": pack_w,
            "piece_weight_g": piece_w,
            "unit_label": unit_label,
            "popularity": popularity,
            "source": "OpenFoodFacts",
        })

    print(f"Harvested {len(raw_hits):,} raw hits -> {len(kept):,} validated RU candidates in {time.time() - t0:.1f}s.")
    tmp_cache = cache_path + ".tmp"
    with open(tmp_cache, "w", encoding="utf-8") as fh:
        for row in kept:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
    os.replace(tmp_cache, cache_path)
    return kept


def deduplicate_and_rank(candidates: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    # Sort descending by popularity first so highest-quality entry wins collisions
    candidates.sort(key=lambda r: (
        int(r.get("popularity") or 0),
        1 if CYRILLIC_RE.search(r.get("name") or "") else 0,
        1 if r.get("barcode") else 0,
    ), reverse=True)

    by_barcode: Dict[str, Dict[str, Any]] = {}
    no_barcode: List[Dict[str, Any]] = []

    for row in candidates:
        bc = clean_barcode(row.get("barcode") or "")
        if bc:
            if bc not in by_barcode:
                by_barcode[bc] = {**row, "barcode": bc}
        else:
            no_barcode.append({**row, "barcode": None})

    merged = list(by_barcode.values()) + no_barcode
    # Re-sort combined list so curated (no barcode or curated barcode) rank cleanly before name dedup
    merged.sort(key=lambda r: (
        int(r.get("popularity") or 0),
        1 if r.get("barcode") else 0,
    ), reverse=True)

    seen_name_keys: Dict[str, Dict[str, Any]] = {}
    final_list: List[Dict[str, Any]] = []

    for row in merged:
        nkey = normalize_search_text(f"{row.get('brand', '')} {row.get('name', '')}")
        if not nkey:
            continue
        prev = seen_name_keys.get(nkey)
        if prev is not None:
            # Keep distinct barcodes only if macros differ significantly or barcode missing on prev
            if row.get("barcode") and not prev.get("barcode"):
                prev["barcode"] = row["barcode"]
            continue
        seen_name_keys[nkey] = row
        final_list.append(row)

    # Cap total products so SQLite file size stays comfortably in 3–12 MB
    if len(final_list) > MAX_DB_PRODUCTS:
        final_list = final_list[:MAX_DB_PRODUCTS]
    return final_list


def build_sqlite_db(products: List[Dict[str, Any]], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_suffix(".sqlite.tmp")
    if tmp_path.exists():
        tmp_path.unlink()

    conn = sqlite3.connect(str(tmp_path))
    try:
        conn.execute("PRAGMA page_size = 4096;")
        conn.execute("PRAGMA journal_mode = OFF;")
        conn.execute("PRAGMA synchronous = OFF;")
        conn.execute("PRAGMA temp_store = MEMORY;")

        conn.execute("""
            CREATE TABLE products (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                barcode TEXT,
                name TEXT NOT NULL,
                brand TEXT NOT NULL DEFAULT '',
                search_norm TEXT NOT NULL,
                cal100 REAL NOT NULL,
                p100 REAL NOT NULL,
                f100 REAL NOT NULL,
                c100 REAL NOT NULL,
                pack_weight_g REAL,
                piece_weight_g REAL,
                unit_label TEXT NOT NULL DEFAULT 'г',
                popularity INTEGER NOT NULL DEFAULT 0,
                source TEXT NOT NULL DEFAULT 'OpenFoodFacts'
            );
        """)

        conn.execute("""
            CREATE VIRTUAL TABLE products_fts USING fts5(
                search_norm,
                brand,
                content='products',
                content_rowid='id',
                tokenize='unicode61 remove_diacritics 2',
                prefix='2 3 4'
            );
        """)

        insert_sql = """
            INSERT INTO products (
                barcode, name, brand, search_norm,
                cal100, p100, f100, c100,
                pack_weight_g, piece_weight_g, unit_label, popularity, source
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

        batch = []
        for p in products:
            snorm = enrich_search_norm(p["name"], p.get("brand", ""), p.get("keywords"))
            batch.append((
                p.get("barcode"),
                p["name"],
                p.get("brand", ""),
                snorm,
                float(p["cal100"]),
                float(p["p100"]),
                float(p["f100"]),
                float(p["c100"]),
                float(p["pack_weight_g"]) if p.get("pack_weight_g") else None,
                float(p["piece_weight_g"]) if p.get("piece_weight_g") else None,
                p.get("unit_label") or "г",
                int(p.get("popularity") or 0),
                p.get("source") or "OpenFoodFacts",
            ))

        conn.executemany(insert_sql, batch)
        conn.execute("CREATE INDEX idx_products_barcode ON products(barcode) WHERE barcode IS NOT NULL AND barcode != '';")
        conn.execute("CREATE INDEX idx_products_popularity ON products(popularity DESC);")
        conn.execute("INSERT INTO products_fts(products_fts) VALUES('rebuild');")
        conn.execute("INSERT INTO products_fts(products_fts) VALUES('optimize');")
        conn.execute("ANALYZE;")
        conn.commit()

        conn.execute("PRAGMA journal_mode = DELETE;")
        conn.execute("VACUUM;")
        conn.commit()
    finally:
        conn.close()

    os.replace(str(tmp_path), str(out_path))


def run_verification_queries(db_path: Path) -> None:
    size_mb = db_path.stat().st_size / (1024 * 1024)
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    total = conn.execute("SELECT COUNT(*) FROM products").fetchone()[0]
    barcodes_cnt = conn.execute("SELECT COUNT(*) FROM products WHERE barcode IS NOT NULL AND barcode != ''").fetchone()[0]
    print(f"\n=== SQLite DB Built: {db_path} ===")
    print(f"Size: {size_mb:.2f} MB | Products: {total:,} | With Barcode: {barcodes_cnt:,}")

    queries = ["барни", "барни шоколад", "пестравский", "dr korner", "4600375913798", "грудка", "яйцо"]
    for q in queries:
        t0 = time.perf_counter()
        if q.isdigit():
            rows = conn.execute(
                "SELECT id, barcode, name, brand, cal100, p100, f100, c100, pack_weight_g, piece_weight_g, unit_label, source FROM products WHERE barcode = ? LIMIT 5",
                (q,),
            ).fetchall()
        else:
            tokens = normalize_search_text(q).split()
            fts_q = " AND ".join(f'"{t}"*' for t in tokens if t)
            rows = conn.execute(
                """
                SELECT p.id, p.barcode, p.name, p.brand, p.cal100, p.p100, p.f100, p.c100, p.pack_weight_g, p.piece_weight_g, p.unit_label, p.source
                FROM products_fts f
                JOIN products p ON p.id = f.rowid
                WHERE products_fts MATCH ?
                ORDER BY p.popularity DESC, bm25(products_fts) ASC
                LIMIT 5
                """,
                (fts_q,),
            ).fetchall()
        ms = (time.perf_counter() - t0) * 1000.0
        print(f"\nQuery '{q}' -> {len(rows)} hits in {ms:.2f} ms:")
        for r in rows:
            print(f"  [{r['barcode'] or 'no-bc'}] {r['brand']} | {r['name']} | {r['cal100']} kcal (P{r['p100']}/F{r['f100']}/C{r['c100']}) | pack={r['pack_weight_g']} piece={r['piece_weight_g']} ({r['unit_label']}) [{r['source']}]")
    conn.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Build offline Russian food FTS5 database")
    parser.add_argument("--refresh", action="store_true", help="Force re-download from OpenFoodFacts bulk TSV")
    parser.add_argument("--cache", default=DEFAULT_CACHE_PATH, help="Temporary OFF RU candidate JSONL cache")
    parser.add_argument("--out", default=str(OUTPUT_DB_PATH), help="Output SQLite path")
    args = parser.parse_args()

    curated_builtin = [dict(x) for x in CURATED_RU_PRODUCTS]
    curated_dishes = [dict(x) for x in CURATED_DISHES_AND_BRANDS]
    curated_html = extract_curated_from_index_html()
    off_rows = harvest_off_russia_searchalicious(args.cache, refresh=args.refresh)

    all_candidates = curated_builtin + curated_dishes + curated_html + off_rows
    final_products = deduplicate_and_rank(all_candidates)
    out_path = Path(args.out)
    build_sqlite_db(final_products, out_path)
    run_verification_queries(out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
