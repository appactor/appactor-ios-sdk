import Foundation

/// Localized UI strings for validation, checkout, and navigation.
enum ScreenLocalizedStrings {
    private struct BundleTable: Sendable {
        let defaultFieldName: String
        let defaultQuestionName: String
        let requiredField: String
        let invalidEmail: String
        let invalidNumber: String
        let numberRange: String
        let numberMin: String
        let numberMax: String
        let lengthRange: String
        let lengthMin: String
        let lengthMax: String
        let invalidValue: String
        let choiceMinOne: String
        let choiceMinCount: String
        let priceConfirmTitle: String
        let priceUpdatedTitle: String
        let priceConfirmBody: String
        let priceUpdatedBody: String
        let confirmPurchase: String
        let cancel: String
        let back: String
        let close: String
        let periodDay: String
        let periodDays: String
        let periodWeek: String
        let periodWeeks: String
        let periodMonth: String
        let periodMonths: String
        let periodYear: String
        let periodYears: String
        let periodPerFormat: String
        let introFreeTrial: String
        let introPayAsYouGo: String
        let introPayUpFront: String
        let introSummaryFormat: String
        let introIneligible: String
        let promoOffersCount: String
    }

    private static let tables: [String: BundleTable] = [
        "en": BundleTable(
            defaultFieldName: "This field",
            defaultQuestionName: "This question",
            requiredField: "{name} is required.",
            invalidEmail: "Enter a valid email address.",
            invalidNumber: "Enter a valid number.",
            numberRange: "Enter a number between {min} and {max}.",
            numberMin: "Enter a number of at least {min}.",
            numberMax: "Enter a number of at most {max}.",
            lengthRange: "Enter between {min} and {max} characters.",
            lengthMin: "Enter at least {min} characters.",
            lengthMax: "Enter at most {max} characters.",
            invalidValue: "Enter a valid value.",
            choiceMinOne: "Select an option for {name}.",
            choiceMinCount: "Select at least {count} options for {name}.",
            priceConfirmTitle: "Confirm Purchase Terms",
            priceUpdatedTitle: "Price or Terms Updated",
            priceConfirmBody: "Please confirm the live App Store terms for {name}:\n\nCurrent: {current}",
            priceUpdatedBody: "{name} changed before checkout.\n\nDisplayed: {previous}\nCurrent: {current}\n\nDo you want to continue with the current terms?",
            confirmPurchase: "Confirm Purchase",
            cancel: "Cancel",
            back: "Back",
            close: "Close",
            periodDay: "day",
            periodDays: "days",
            periodWeek: "week",
            periodWeeks: "weeks",
            periodMonth: "month",
            periodMonths: "months",
            periodYear: "year",
            periodYears: "years",
            periodPerFormat: "per {value} {unit}",
            introFreeTrial: "free trial",
            introPayAsYouGo: "pay as you go",
            introPayUpFront: "pay up front",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Introductory offer ineligible",
            promoOffersCount: "{count} promo offer(s)"
        ),
        "tr": BundleTable(
            defaultFieldName: "Bu alan",
            defaultQuestionName: "Bu soru",
            requiredField: "{name} zorunludur.",
            invalidEmail: "Geçerli bir e-posta adresi girin.",
            invalidNumber: "Geçerli bir sayı girin.",
            numberRange: "{min} ile {max} arasında bir sayı girin.",
            numberMin: "En az {min} olan bir sayı girin.",
            numberMax: "En fazla {max} olan bir sayı girin.",
            lengthRange: "{min} ile {max} arasında karakter girin.",
            lengthMin: "En az {min} karakter girin.",
            lengthMax: "En fazla {max} karakter girin.",
            invalidValue: "Geçerli bir değer girin.",
            choiceMinOne: "{name} için bir seçenek belirleyin.",
            choiceMinCount: "{name} için en az {count} seçenek belirleyin.",
            priceConfirmTitle: "Satın Alma Koşullarını Onayla",
            priceUpdatedTitle: "Fiyat veya Koşullar Güncellendi",
            priceConfirmBody: "{name} için güncel App Store koşullarını onaylayın:\n\nGüncel: {current}",
            priceUpdatedBody: "{name} ödeme öncesinde değişti.\n\nGösterilen: {previous}\nGüncel: {current}\n\nGüncel koşullarla devam etmek istiyor musunuz?",
            confirmPurchase: "Satın Almayı Onayla",
            cancel: "Vazgeç",
            back: "Geri",
            close: "Kapat",
            periodDay: "gün",
            periodDays: "gün",
            periodWeek: "hafta",
            periodWeeks: "hafta",
            periodMonth: "ay",
            periodMonths: "ay",
            periodYear: "yıl",
            periodYears: "yıl",
            periodPerFormat: "{value} {unit} başına",
            introFreeTrial: "ücretsiz deneme",
            introPayAsYouGo: "kullandıkça öde",
            introPayUpFront: "peşin ödeme",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Tanıtım teklifine uygun değil",
            promoOffersCount: "{count} promosyon teklifi"
        ),
        "es": BundleTable(
            defaultFieldName: "Este campo",
            defaultQuestionName: "Esta pregunta",
            requiredField: "{name} es obligatorio.",
            invalidEmail: "Introduce un correo electrónico válido.",
            invalidNumber: "Introduce un número válido.",
            numberRange: "Introduce un número entre {min} y {max}.",
            numberMin: "Introduce un número de al menos {min}.",
            numberMax: "Introduce un número de como máximo {max}.",
            lengthRange: "Introduce entre {min} y {max} caracteres.",
            lengthMin: "Introduce al menos {min} caracteres.",
            lengthMax: "Introduce como máximo {max} caracteres.",
            invalidValue: "Introduce un valor válido.",
            choiceMinOne: "Selecciona una opción para {name}.",
            choiceMinCount: "Selecciona al menos {count} opciones para {name}.",
            priceConfirmTitle: "Confirmar condiciones de compra",
            priceUpdatedTitle: "Precio o condiciones actualizados",
            priceConfirmBody: "Confirma las condiciones actuales del App Store para {name}:\n\nActual: {current}",
            priceUpdatedBody: "{name} cambió antes del pago.\n\nMostrado: {previous}\nActual: {current}\n\n¿Deseas continuar con las condiciones actuales?",
            confirmPurchase: "Confirmar compra",
            cancel: "Cancelar",
            back: "Atrás",
            close: "Cerrar",
            periodDay: "día",
            periodDays: "días",
            periodWeek: "semana",
            periodWeeks: "semanas",
            periodMonth: "mes",
            periodMonths: "meses",
            periodYear: "año",
            periodYears: "años",
            periodPerFormat: "cada {value} {unit}",
            introFreeTrial: "prueba gratuita",
            introPayAsYouGo: "pago por uso",
            introPayUpFront: "pago único inicial",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Oferta de introducción no disponible",
            promoOffersCount: "{count} oferta(s) promocional(es)"
        ),
        "fr": BundleTable(
            defaultFieldName: "Ce champ",
            defaultQuestionName: "Cette question",
            requiredField: "{name} est obligatoire.",
            invalidEmail: "Saisissez une adresse e-mail valide.",
            invalidNumber: "Saisissez un nombre valide.",
            numberRange: "Saisissez un nombre compris entre {min} et {max}.",
            numberMin: "Saisissez un nombre supérieur ou égal à {min}.",
            numberMax: "Saisissez un nombre inférieur ou égal à {max}.",
            lengthRange: "Saisissez entre {min} et {max} caractères.",
            lengthMin: "Saisissez au moins {min} caractères.",
            lengthMax: "Saisissez au plus {max} caractères.",
            invalidValue: "Saisissez une valeur valide.",
            choiceMinOne: "Sélectionnez une option pour {name}.",
            choiceMinCount: "Sélectionnez au moins {count} options pour {name}.",
            priceConfirmTitle: "Confirmer les conditions d'achat",
            priceUpdatedTitle: "Prix ou conditions mis à jour",
            priceConfirmBody: "Veuillez confirmer les conditions actuelles de l'App Store pour {name} :\n\nActuel : {current}",
            priceUpdatedBody: "{name} a changé avant le paiement.\n\nAffiché : {previous}\nActuel : {current}\n\nSouhaitez-vous continuer avec les conditions actuelles ?",
            confirmPurchase: "Confirmer l'achat",
            cancel: "Annuler",
            back: "Retour",
            close: "Fermer",
            periodDay: "jour",
            periodDays: "jours",
            periodWeek: "semaine",
            periodWeeks: "semaines",
            periodMonth: "mois",
            periodMonths: "mois",
            periodYear: "an",
            periodYears: "ans",
            periodPerFormat: "/ {value} {unit}",
            introFreeTrial: "essai gratuit",
            introPayAsYouGo: "paiement à l'usage",
            introPayUpFront: "paiement anticipé",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Offre de lancement non éligible",
            promoOffersCount: "{count} offre(s) promotionnelle(s)"
        ),
        "de": BundleTable(
            defaultFieldName: "Dieses Feld",
            defaultQuestionName: "Diese Frage",
            requiredField: "{name} ist erforderlich.",
            invalidEmail: "Gib eine gültige E-Mail-Adresse ein.",
            invalidNumber: "Gib eine gültige Zahl ein.",
            numberRange: "Gib eine Zahl zwischen {min} und {max} ein.",
            numberMin: "Gib eine Zahl von mindestens {min} ein.",
            numberMax: "Gib eine Zahl von höchstens {max} ein.",
            lengthRange: "Gib zwischen {min} und {max} Zeichen ein.",
            lengthMin: "Gib mindestens {min} Zeichen ein.",
            lengthMax: "Gib höchstens {max} Zeichen ein.",
            invalidValue: "Gib einen gültigen Wert ein.",
            choiceMinOne: "Wähle eine Option für {name}.",
            choiceMinCount: "Wähle mindestens {count} Optionen für {name}.",
            priceConfirmTitle: "Kaufbedingungen bestätigen",
            priceUpdatedTitle: "Preis oder Bedingungen aktualisiert",
            priceConfirmBody: "Bitte bestätige die aktuellen App-Store-Bedingungen für {name}:\n\nAktuell: {current}",
            priceUpdatedBody: "{name} hat sich vor dem Kauf geändert.\n\nAngezeigt: {previous}\nAktuell: {current}\n\nMöchtest du mit den aktuellen Bedingungen fortfahren?",
            confirmPurchase: "Kauf bestätigen",
            cancel: "Abbrechen",
            back: "Zurück",
            close: "Schließen",
            periodDay: "Tag",
            periodDays: "Tage",
            periodWeek: "Woche",
            periodWeeks: "Wochen",
            periodMonth: "Monat",
            periodMonths: "Monate",
            periodYear: "Jahr",
            periodYears: "Jahre",
            periodPerFormat: "pro {value} {unit}",
            introFreeTrial: "kostenlose Testphase",
            introPayAsYouGo: "nutzungsabhängig",
            introPayUpFront: "Vorabzahlung",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Einführungsangebot nicht verfügbar",
            promoOffersCount: "{count} Werbeangebot(e)"
        ),
        "pt": BundleTable(
            defaultFieldName: "Este campo",
            defaultQuestionName: "Esta pergunta",
            requiredField: "{name} é obrigatório.",
            invalidEmail: "Digite um endereço de e-mail válido.",
            invalidNumber: "Digite um número válido.",
            numberRange: "Digite um número entre {min} e {max}.",
            numberMin: "Digite um número de pelo menos {min}.",
            numberMax: "Digite um número de no máximo {max}.",
            lengthRange: "Digite entre {min} e {max} caracteres.",
            lengthMin: "Digite pelo menos {min} caracteres.",
            lengthMax: "Digite no máximo {max} caracteres.",
            invalidValue: "Digite um valor válido.",
            choiceMinOne: "Selecione uma opção para {name}.",
            choiceMinCount: "Selecione pelo menos {count} opções para {name}.",
            priceConfirmTitle: "Confirmar termos da compra",
            priceUpdatedTitle: "Preço ou termos atualizados",
            priceConfirmBody: "Confirme os termos atuais da App Store para {name}:\n\nAtual: {current}",
            priceUpdatedBody: "{name} mudou antes da compra.\n\nExibido: {previous}\nAtual: {current}\n\nDeseja continuar com os termos atuais?",
            confirmPurchase: "Confirmar compra",
            cancel: "Cancelar",
            back: "Voltar",
            close: "Fechar",
            periodDay: "dia",
            periodDays: "dias",
            periodWeek: "semana",
            periodWeeks: "semanas",
            periodMonth: "mês",
            periodMonths: "meses",
            periodYear: "ano",
            periodYears: "anos",
            periodPerFormat: "a cada {value} {unit}",
            introFreeTrial: "teste grátis",
            introPayAsYouGo: "pague conforme usar",
            introPayUpFront: "pagamento antecipado",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Oferta introdutória indisponível",
            promoOffersCount: "{count} oferta(s) promocional(is)"
        ),
        "it": BundleTable(
            defaultFieldName: "Questo campo",
            defaultQuestionName: "Questa domanda",
            requiredField: "{name} è obbligatorio.",
            invalidEmail: "Inserisci un indirizzo email valido.",
            invalidNumber: "Inserisci un numero valido.",
            numberRange: "Inserisci un numero compreso tra {min} e {max}.",
            numberMin: "Inserisci un numero di almeno {min}.",
            numberMax: "Inserisci un numero di al massimo {max}.",
            lengthRange: "Inserisci tra {min} e {max} caratteri.",
            lengthMin: "Inserisci almeno {min} caratteri.",
            lengthMax: "Inserisci al massimo {max} caratteri.",
            invalidValue: "Inserisci un valore valido.",
            choiceMinOne: "Seleziona un'opzione per {name}.",
            choiceMinCount: "Seleziona almeno {count} opzioni per {name}.",
            priceConfirmTitle: "Conferma le condizioni d'acquisto",
            priceUpdatedTitle: "Prezzo o condizioni aggiornati",
            priceConfirmBody: "Conferma le condizioni attuali dell'App Store per {name}:\n\nAttuale: {current}",
            priceUpdatedBody: "{name} è cambiato prima dell'acquisto.\n\nMostrato: {previous}\nAttuale: {current}\n\nVuoi continuare con le condizioni attuali?",
            confirmPurchase: "Conferma acquisto",
            cancel: "Annulla",
            back: "Indietro",
            close: "Chiudi",
            periodDay: "giorno",
            periodDays: "giorni",
            periodWeek: "settimana",
            periodWeeks: "settimane",
            periodMonth: "mese",
            periodMonths: "mesi",
            periodYear: "anno",
            periodYears: "anni",
            periodPerFormat: "ogni {value} {unit}",
            introFreeTrial: "prova gratuita",
            introPayAsYouGo: "a consumo",
            introPayUpFront: "pagamento anticipato",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Offerta di benvenuto non disponibile",
            promoOffersCount: "{count} offerta/e promozionale/i"
        ),
        "nl": BundleTable(
            defaultFieldName: "Dit veld",
            defaultQuestionName: "Deze vraag",
            requiredField: "{name} is verplicht.",
            invalidEmail: "Voer een geldig e-mailadres in.",
            invalidNumber: "Voer een geldig getal in.",
            numberRange: "Voer een getal tussen {min} en {max} in.",
            numberMin: "Voer een getal van minimaal {min} in.",
            numberMax: "Voer een getal van maximaal {max} in.",
            lengthRange: "Voer tussen {min} en {max} tekens in.",
            lengthMin: "Voer minimaal {min} tekens in.",
            lengthMax: "Voer maximaal {max} tekens in.",
            invalidValue: "Voer een geldige waarde in.",
            choiceMinOne: "Selecteer een optie voor {name}.",
            choiceMinCount: "Selecteer minimaal {count} opties voor {name}.",
            priceConfirmTitle: "Aankoopvoorwaarden bevestigen",
            priceUpdatedTitle: "Prijs of voorwaarden bijgewerkt",
            priceConfirmBody: "Bevestig de huidige App Store-voorwaarden voor {name}:\n\nHuidig: {current}",
            priceUpdatedBody: "{name} is gewijzigd vóór het afrekenen.\n\nGetoond: {previous}\nHuidig: {current}\n\nWil je doorgaan met de huidige voorwaarden?",
            confirmPurchase: "Aankoop bevestigen",
            cancel: "Annuleren",
            back: "Terug",
            close: "Sluiten",
            periodDay: "dag",
            periodDays: "dagen",
            periodWeek: "week",
            periodWeeks: "weken",
            periodMonth: "maand",
            periodMonths: "maanden",
            periodYear: "jaar",
            periodYears: "jaar",
            periodPerFormat: "per {value} {unit}",
            introFreeTrial: "gratis proefperiode",
            introPayAsYouGo: "betalen per gebruik",
            introPayUpFront: "vooraf betalen",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Introductieaanbieding niet beschikbaar",
            promoOffersCount: "{count} promotieaanbieding(en)"
        ),
        "ja": BundleTable(
            defaultFieldName: "この項目",
            defaultQuestionName: "この質問",
            requiredField: "{name}は必須です。",
            invalidEmail: "有効なメールアドレスを入力してください。",
            invalidNumber: "有効な数値を入力してください。",
            numberRange: "{min}から{max}の間の数値を入力してください。",
            numberMin: "{min}以上の数値を入力してください。",
            numberMax: "{max}以下の数値を入力してください。",
            lengthRange: "{min}文字から{max}文字の間で入力してください。",
            lengthMin: "{min}文字以上入力してください。",
            lengthMax: "{max}文字以内で入力してください。",
            invalidValue: "有効な値を入力してください。",
            choiceMinOne: "{name}のオプションを選択してください。",
            choiceMinCount: "{name}のオプションを少なくとも{count}個選択してください。",
            priceConfirmTitle: "購入条件を確認",
            priceUpdatedTitle: "価格または条件が更新されました",
            priceConfirmBody: "{name}の現在のApp Store条件を確認してください：\n\n現在: {current}",
            priceUpdatedBody: "{name}が購入前に変更されました。\n\n表示: {previous}\n現在: {current}\n\n現在の条件で続行しますか？",
            confirmPurchase: "購入を確定",
            cancel: "キャンセル",
            back: "戻る",
            close: "閉じる",
            periodDay: "日",
            periodDays: "日",
            periodWeek: "週間",
            periodWeeks: "週間",
            periodMonth: "か月",
            periodMonths: "か月",
            periodYear: "年",
            periodYears: "年",
            periodPerFormat: "{value}{unit}ごと",
            introFreeTrial: "無料トライアル",
            introPayAsYouGo: "従量課金",
            introPayUpFront: "前払い",
            introSummaryFormat: "{mode} {price}（{duration}）",
            introIneligible: "初回オファー対象外",
            promoOffersCount: "プロモーションオファー {count}件"
        ),
        "ko": BundleTable(
            defaultFieldName: "이 항목",
            defaultQuestionName: "이 질문",
            requiredField: "{name}은(는) 필수입니다.",
            invalidEmail: "올바른 이메일 주소를 입력하세요.",
            invalidNumber: "올바른 숫자를 입력하세요.",
            numberRange: "{min}에서 {max} 사이의 숫자를 입력하세요.",
            numberMin: "{min} 이상의 숫자를 입력하세요.",
            numberMax: "{max} 이하의 숫자를 입력하세요.",
            lengthRange: "{min}자에서 {max}자 사이로 입력하세요.",
            lengthMin: "{min}자 이상 입력하세요.",
            lengthMax: "{max}자 이하로 입력하세요.",
            invalidValue: "올바른 값을 입력하세요.",
            choiceMinOne: "{name}의 옵션을 선택하세요.",
            choiceMinCount: "{name}의 옵션을 최소 {count}개 선택하세요.",
            priceConfirmTitle: "구매 조건 확인",
            priceUpdatedTitle: "가격 또는 조건이 업데이트됨",
            priceConfirmBody: "{name}의 최신 App Store 조건을 확인하세요:\n\n현재: {current}",
            priceUpdatedBody: "결제 전에 {name}이(가) 변경되었습니다.\n\n표시됨: {previous}\n현재: {current}\n\n현재 조건으로 계속하시겠습니까?",
            confirmPurchase: "구매 확인",
            cancel: "취소",
            back: "뒤로",
            close: "닫기",
            periodDay: "일",
            periodDays: "일",
            periodWeek: "주",
            periodWeeks: "주",
            periodMonth: "개월",
            periodMonths: "개월",
            periodYear: "년",
            periodYears: "년",
            periodPerFormat: "{value}{unit}마다",
            introFreeTrial: "무료 체험",
            introPayAsYouGo: "사용량 기반 결제",
            introPayUpFront: "선불 결제",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "신규 할인 혜택 적용 불가",
            promoOffersCount: "프로모션 혜택 {count}개"
        ),
        "zh-Hans": BundleTable(
            defaultFieldName: "此字段",
            defaultQuestionName: "此问题",
            requiredField: "{name}为必填项。",
            invalidEmail: "请输入有效的电子邮件地址。",
            invalidNumber: "请输入有效的数字。",
            numberRange: "请输入介于 {min} 和 {max} 之间的数字。",
            numberMin: "请输入不小于 {min} 的数字。",
            numberMax: "请输入不大于 {max} 的数字。",
            lengthRange: "请输入 {min} 到 {max} 个字符。",
            lengthMin: "请至少输入 {min} 个字符。",
            lengthMax: "最多输入 {max} 个字符。",
            invalidValue: "请输入有效的值。",
            choiceMinOne: "请为{name}选择一个选项。",
            choiceMinCount: "请为{name}至少选择 {count} 个选项。",
            priceConfirmTitle: "确认购买条款",
            priceUpdatedTitle: "价格或条款已更新",
            priceConfirmBody: "请确认 {name} 的当前 App Store 条款：\n\n当前：{current}",
            priceUpdatedBody: "{name} 在结账前已变更。\n\n显示：{previous}\n当前：{current}\n\n是否继续使用当前条款购买？",
            confirmPurchase: "确认购买",
            cancel: "取消",
            back: "返回",
            close: "关闭",
            periodDay: "天",
            periodDays: "天",
            periodWeek: "周",
            periodWeeks: "周",
            periodMonth: "个月",
            periodMonths: "个月",
            periodYear: "年",
            periodYears: "年",
            periodPerFormat: "每 {value} {unit}",
            introFreeTrial: "免费试用",
            introPayAsYouGo: "按期付费",
            introPayUpFront: "预付",
            introSummaryFormat: "{mode} {price}（{duration}）",
            introIneligible: "不符合新用户优惠条件",
            promoOffersCount: "{count} 个促销优惠"
        ),
        "zh-Hant": BundleTable(
            defaultFieldName: "此欄位",
            defaultQuestionName: "此問題",
            requiredField: "{name}為必填項目。",
            invalidEmail: "請輸入有效的電子郵件地址。",
            invalidNumber: "請輸入有效的數字。",
            numberRange: "請輸入介於 {min} 與 {max} 之間的數字。",
            numberMin: "請輸入不小於 {min} 的數字。",
            numberMax: "請輸入不大於 {max} 的數字。",
            lengthRange: "請輸入 {min} 到 {max} 個字元。",
            lengthMin: "請至少輸入 {min} 個字元。",
            lengthMax: "最多輸入 {max} 個字元。",
            invalidValue: "請輸入有效的值。",
            choiceMinOne: "請為{name}選擇一個選項。",
            choiceMinCount: "請為{name}至少選擇 {count} 個選項。",
            priceConfirmTitle: "確認購買條款",
            priceUpdatedTitle: "價格或條款已更新",
            priceConfirmBody: "請確認 {name} 目前的 App Store 條款：\n\n目前：{current}",
            priceUpdatedBody: "{name} 在結帳前已變更。\n\n顯示：{previous}\n目前：{current}\n\n是否要以目前的條款繼續？",
            confirmPurchase: "確認購買",
            cancel: "取消",
            back: "返回",
            close: "關閉",
            periodDay: "天",
            periodDays: "天",
            periodWeek: "週",
            periodWeeks: "週",
            periodMonth: "個月",
            periodMonths: "個月",
            periodYear: "年",
            periodYears: "年",
            periodPerFormat: "每 {value} {unit}",
            introFreeTrial: "免費試用",
            introPayAsYouGo: "按期付費",
            introPayUpFront: "預付",
            introSummaryFormat: "{mode} {price}（{duration}）",
            introIneligible: "不符合首次優惠資格",
            promoOffersCount: "{count} 個促銷優惠"
        ),
        "ar": BundleTable(
            defaultFieldName: "هذا الحقل",
            defaultQuestionName: "هذا السؤال",
            requiredField: "{name} مطلوب.",
            invalidEmail: "أدخل عنوان بريد إلكتروني صالحًا.",
            invalidNumber: "أدخل رقمًا صالحًا.",
            numberRange: "أدخل رقمًا بين {min} و{max}.",
            numberMin: "أدخل رقمًا لا يقل عن {min}.",
            numberMax: "أدخل رقمًا لا يزيد عن {max}.",
            lengthRange: "أدخل ما بين {min} و{max} حرفًا.",
            lengthMin: "أدخل {min} أحرف على الأقل.",
            lengthMax: "أدخل {max} أحرف كحد أقصى.",
            invalidValue: "أدخل قيمة صالحة.",
            choiceMinOne: "اختر خيارًا لـ {name}.",
            choiceMinCount: "اختر {count} خيارات على الأقل لـ {name}.",
            priceConfirmTitle: "تأكيد شروط الشراء",
            priceUpdatedTitle: "تم تحديث السعر أو الشروط",
            priceConfirmBody: "يرجى تأكيد شروط App Store الحالية لـ {name}:\n\nالحالي: {current}",
            priceUpdatedBody: "تغير {name} قبل الدفع.\n\nالمعروض: {previous}\nالحالي: {current}\n\nهل تريد المتابعة بالشروط الحالية؟",
            confirmPurchase: "تأكيد الشراء",
            cancel: "إلغاء",
            back: "رجوع",
            close: "إغلاق",
            periodDay: "يوم",
            periodDays: "أيام",
            periodWeek: "أسبوع",
            periodWeeks: "أسابيع",
            periodMonth: "شهر",
            periodMonths: "أشهر",
            periodYear: "سنة",
            periodYears: "سنوات",
            periodPerFormat: "لكل {value} {unit}",
            introFreeTrial: "تجربة مجانية",
            introPayAsYouGo: "الدفع حسب الفترة",
            introPayUpFront: "الدفع مقدمًا",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "العرض التمهيدي غير متاح",
            promoOffersCount: "عروض ترويجية: {count}"
        ),
        "ru": BundleTable(
            defaultFieldName: "Это поле",
            defaultQuestionName: "Этот вопрос",
            requiredField: "Поле «{name}» обязательно.",
            invalidEmail: "Введите корректный адрес электронной почты.",
            invalidNumber: "Введите корректное число.",
            numberRange: "Введите число от {min} до {max}.",
            numberMin: "Введите число не меньше {min}.",
            numberMax: "Введите число не больше {max}.",
            lengthRange: "Введите от {min} до {max} символов.",
            lengthMin: "Введите не менее {min} символов.",
            lengthMax: "Введите не более {max} символов.",
            invalidValue: "Введите корректное значение.",
            choiceMinOne: "Выберите вариант для «{name}».",
            choiceMinCount: "Выберите не менее {count} вариантов для «{name}».",
            priceConfirmTitle: "Подтвердите условия покупки",
            priceUpdatedTitle: "Цена или условия обновлены",
            priceConfirmBody: "Подтвердите актуальные условия App Store для {name}:\n\nТекущие: {current}",
            priceUpdatedBody: "{name} изменился перед оплатой.\n\nПоказано: {previous}\nТекущие: {current}\n\nПродолжить с текущими условиями?",
            confirmPurchase: "Подтвердить покупку",
            cancel: "Отмена",
            back: "Назад",
            close: "Закрыть",
            periodDay: "день",
            periodDays: "дн.",
            periodWeek: "неделя",
            periodWeeks: "нед.",
            periodMonth: "месяц",
            periodMonths: "мес.",
            periodYear: "год",
            periodYears: "г.",
            periodPerFormat: "/ {value} {unit}",
            introFreeTrial: "бесплатный пробный период",
            introPayAsYouGo: "поэтапная оплата",
            introPayUpFront: "единовременная предоплата",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Вводное предложение недоступно",
            promoOffersCount: "Промопредложений: {count}"
        ),
        "pl": BundleTable(
            defaultFieldName: "To pole",
            defaultQuestionName: "To pytanie",
            requiredField: "Pole {name} jest wymagane.",
            invalidEmail: "Wprowadź prawidłowy adres e-mail.",
            invalidNumber: "Wprowadź prawidłową liczbę.",
            numberRange: "Wprowadź liczbę od {min} do {max}.",
            numberMin: "Wprowadź liczbę co najmniej {min}.",
            numberMax: "Wprowadź liczbę co najwyżej {max}.",
            lengthRange: "Wprowadź od {min} do {max} znaków.",
            lengthMin: "Wprowadź co najmniej {min} znaków.",
            lengthMax: "Wprowadź co najwyżej {max} znaków.",
            invalidValue: "Wprowadź prawidłową wartość.",
            choiceMinOne: "Wybierz opcję dla: {name}.",
            choiceMinCount: "Wybierz co najmniej {count} opcji dla: {name}.",
            priceConfirmTitle: "Potwierdź warunki zakupu",
            priceUpdatedTitle: "Cena lub warunki zostały zaktualizowane",
            priceConfirmBody: "Potwierdź aktualne warunki App Store dla {name}:\n\nAktualne: {current}",
            priceUpdatedBody: "{name} zmieniło się przed płatnością.\n\nWyświetlane: {previous}\nAktualne: {current}\n\nCzy chcesz kontynuować na aktualnych warunkach?",
            confirmPurchase: "Potwierdź zakup",
            cancel: "Anuluj",
            back: "Wstecz",
            close: "Zamknij",
            periodDay: "dzień",
            periodDays: "dni",
            periodWeek: "tydzień",
            periodWeeks: "tyg.",
            periodMonth: "miesiąc",
            periodMonths: "mies.",
            periodYear: "rok",
            periodYears: "lata",
            periodPerFormat: "co {value} {unit}",
            introFreeTrial: "bezpłatny okres próbny",
            introPayAsYouGo: "płatność cykliczna",
            introPayUpFront: "płatność z góry",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Oferta wstępna niedostępna",
            promoOffersCount: "Oferty promocyjne: {count}"
        ),
        "sv": BundleTable(
            defaultFieldName: "Det här fältet",
            defaultQuestionName: "Den här frågan",
            requiredField: "{name} krävs.",
            invalidEmail: "Ange en giltig e-postadress.",
            invalidNumber: "Ange ett giltigt nummer.",
            numberRange: "Ange ett nummer mellan {min} och {max}.",
            numberMin: "Ange ett nummer som är minst {min}.",
            numberMax: "Ange ett nummer som är högst {max}.",
            lengthRange: "Ange mellan {min} och {max} tecken.",
            lengthMin: "Ange minst {min} tecken.",
            lengthMax: "Ange högst {max} tecken.",
            invalidValue: "Ange ett giltigt värde.",
            choiceMinOne: "Välj ett alternativ för {name}.",
            choiceMinCount: "Välj minst {count} alternativ för {name}.",
            priceConfirmTitle: "Bekräfta köpvillkor",
            priceUpdatedTitle: "Pris eller villkor uppdaterade",
            priceConfirmBody: "Bekräfta de aktuella App Store-villkoren för {name}:\n\nAktuella: {current}",
            priceUpdatedBody: "{name} ändrades före köp.\n\nVisat: {previous}\nAktuella: {current}\n\nVill du fortsätta med de aktuella villkoren?",
            confirmPurchase: "Bekräfta köp",
            cancel: "Avbryt",
            back: "Tillbaka",
            close: "Stäng",
            periodDay: "dag",
            periodDays: "dagar",
            periodWeek: "vecka",
            periodWeeks: "veckor",
            periodMonth: "månad",
            periodMonths: "månader",
            periodYear: "år",
            periodYears: "år",
            periodPerFormat: "per {value} {unit}",
            introFreeTrial: "gratis provperiod",
            introPayAsYouGo: "betala löpande",
            introPayUpFront: "betala i förskott",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "Introduktionserbjudande ej tillgängligt",
            promoOffersCount: "{count} kampanjerbjudande(n)"
        ),
        "hi": BundleTable(
            defaultFieldName: "यह फ़ील्ड",
            defaultQuestionName: "यह प्रश्न",
            requiredField: "{name} आवश्यक है।",
            invalidEmail: "एक मान्य ईमेल पता दर्ज करें।",
            invalidNumber: "एक मान्य संख्या दर्ज करें।",
            numberRange: "{min} और {max} के बीच की संख्या दर्ज करें।",
            numberMin: "कम से कम {min} संख्या दर्ज करें।",
            numberMax: "अधिकतम {max} संख्या दर्ज करें।",
            lengthRange: "{min} से {max} वर्ण दर्ज करें।",
            lengthMin: "कम से कम {min} वर्ण दर्ज करें।",
            lengthMax: "अधिकतम {max} वर्ण दर्ज करें।",
            invalidValue: "एक मान्य मान दर्ज करें।",
            choiceMinOne: "{name} के लिए एक विकल्प चुनें।",
            choiceMinCount: "{name} के लिए कम से कम {count} विकल्प चुनें।",
            priceConfirmTitle: "खरीद की शर्तों की पुष्टि करें",
            priceUpdatedTitle: "कीमत या शर्तें अपडेट की गईं",
            priceConfirmBody: "कृपया {name} के लिए वर्तमान App Store शर्तों की पुष्टि करें:\n\nवर्तमान: {current}",
            priceUpdatedBody: "भुगतान से पहले {name} बदल गया।\n\nप्रदर्शित: {previous}\nवर्तमान: {current}\n\nक्या आप वर्तमान शर्तों के साथ जारी रखना चाहते हैं?",
            confirmPurchase: "खरीद की पुष्टि करें",
            cancel: "रद्द करें",
            back: "वापस",
            close: "बंद करें",
            periodDay: "दिन",
            periodDays: "दिन",
            periodWeek: "सप्ताह",
            periodWeeks: "सप्ताह",
            periodMonth: "महीना",
            periodMonths: "महीने",
            periodYear: "वर्ष",
            periodYears: "वर्ष",
            periodPerFormat: "प्रति {value} {unit}",
            introFreeTrial: "निःशुल्क ट्रायल",
            introPayAsYouGo: "उपयोग के अनुसार भुगतान",
            introPayUpFront: "अग्रिम भुगतान",
            introSummaryFormat: "{mode} {price} ({duration})",
            introIneligible: "प्रारंभिक ऑफ़र उपलब्ध नहीं",
            promoOffersCount: "{count} प्रमोशनल ऑफ़र"
        )
    ]

    /// Normalizes a language tag to a bundled locale key, defaulting to `"en"`.
    static func normalizedLanguage(_ raw: String) -> String {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        guard !cleaned.isEmpty else { return "en" }

        let parts = cleaned.split(separator: "-").map(String.init)
        guard let primary = parts.first, !primary.isEmpty else { return "en" }

        if primary == "zh" {
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return "zh-Hant"
            }
            return "zh-Hans"
        }

        if tables[primary] != nil {
            return primary
        }
        return "en"
    }

    private static func table(for language: String) -> BundleTable {
        tables[normalizedLanguage(language)] ?? tables["en"]!
    }

    static func requiredField(label: String?, language: String) -> String {
        let t = table(for: language)
        let name = (label?.isEmpty == false) ? label! : t.defaultFieldName
        return t.requiredField.replacingOccurrences(of: "{name}", with: name)
    }

    static func invalidEmail(language: String) -> String {
        table(for: language).invalidEmail
    }

    static func invalidNumber(language: String) -> String {
        table(for: language).invalidNumber
    }

    static func numberRange(min: String, max: String, language: String) -> String {
        table(for: language).numberRange
            .replacingOccurrences(of: "{min}", with: min)
            .replacingOccurrences(of: "{max}", with: max)
    }

    static func numberMin(min: String, language: String) -> String {
        table(for: language).numberMin.replacingOccurrences(of: "{min}", with: min)
    }

    static func numberMax(max: String, language: String) -> String {
        table(for: language).numberMax.replacingOccurrences(of: "{max}", with: max)
    }

    static func lengthRange(min: Int, max: Int, language: String) -> String {
        table(for: language).lengthRange
            .replacingOccurrences(of: "{min}", with: String(min))
            .replacingOccurrences(of: "{max}", with: String(max))
    }

    static func lengthMin(min: Int, language: String) -> String {
        table(for: language).lengthMin.replacingOccurrences(of: "{min}", with: String(min))
    }

    static func lengthMax(max: Int, language: String) -> String {
        table(for: language).lengthMax.replacingOccurrences(of: "{max}", with: String(max))
    }

    static func invalidValue(language: String) -> String {
        table(for: language).invalidValue
    }

    static func choiceMinOne(label: String?, language: String) -> String {
        let t = table(for: language)
        let name = (label?.isEmpty == false) ? label! : t.defaultQuestionName
        return t.choiceMinOne.replacingOccurrences(of: "{name}", with: name)
    }

    static func choiceMinCount(count: Int, label: String?, language: String) -> String {
        let t = table(for: language)
        let name = (label?.isEmpty == false) ? label! : t.defaultQuestionName
        return t.choiceMinCount
            .replacingOccurrences(of: "{count}", with: String(count))
            .replacingOccurrences(of: "{name}", with: name)
    }

    static func priceConfirmTitle(language: String) -> String {
        table(for: language).priceConfirmTitle
    }

    static func priceUpdatedTitle(language: String) -> String {
        table(for: language).priceUpdatedTitle
    }

    static func priceConfirmBody(packageName: String, current: String, language: String) -> String {
        table(for: language).priceConfirmBody
            .replacingOccurrences(of: "{name}", with: packageName)
            .replacingOccurrences(of: "{current}", with: current)
    }

    static func priceUpdatedBody(packageName: String, previous: String, current: String, language: String) -> String {
        table(for: language).priceUpdatedBody
            .replacingOccurrences(of: "{name}", with: packageName)
            .replacingOccurrences(of: "{previous}", with: previous)
            .replacingOccurrences(of: "{current}", with: current)
    }

    static func confirmPurchase(language: String) -> String {
        table(for: language).confirmPurchase
    }

    static func cancel(language: String) -> String {
        table(for: language).cancel
    }

    static func back(language: String) -> String {
        table(for: language).back
    }

    private static let doneTitles: [String: String] = [
        "en": "Done",
        "tr": "Bitti",
        "es": "Listo",
        "fr": "Terminé",
        "de": "Fertig",
        "pt": "Concluído",
        "it": "Fine",
        "nl": "Gereed",
        "ja": "完了",
        "ko": "완료",
        "zh-Hans": "完成",
        "zh-Hant": "完成",
        "ar": "تم",
        "ru": "Готово",
        "pl": "Gotowe",
        "sv": "Klar",
        "hi": "पूर्ण"
    ]

    static func done(language: String) -> String {
        doneTitles[normalizedLanguage(language)] ?? "Done"
    }

    static func close(language: String) -> String {
        table(for: language).close
    }

    static func periodUnit(_ unit: String, value: Int, language: String) -> String {
        let t = table(for: language)
        let singular = value == 1
        switch unit {
        case "day": return singular ? t.periodDay : t.periodDays
        case "week": return singular ? t.periodWeek : t.periodWeeks
        case "month": return singular ? t.periodMonth : t.periodMonths
        case "year": return singular ? t.periodYear : t.periodYears
        default: return unit
        }
    }

    static func introPaymentMode(_ mode: String, language: String) -> String {
        let t = table(for: language)
        switch mode {
        case "freeTrial": return t.introFreeTrial
        case "payAsYouGo": return t.introPayAsYouGo
        case "payUpFront": return t.introPayUpFront
        default: return mode
        }
    }

    static func formatPeriod(value: Int, unit: String, language: String) -> String {
        let t = table(for: language)
        let localizedUnit = periodUnit(unit, value: value, language: language)
        return t.periodPerFormat
            .replacingOccurrences(of: "{value}", with: String(value))
            .replacingOccurrences(of: "{unit}", with: localizedUnit)
    }

    static func formatIntroSummary(
        paymentMode: String,
        localizedPrice: String,
        periodCount: Int,
        periodValue: Int,
        periodUnit: String,
        language: String
    ) -> String {
        let t = table(for: language)
        let localizedMode = introPaymentMode(paymentMode, language: language)
        let localizedUnit = self.periodUnit(periodUnit, value: periodValue, language: language)
        let baseDuration = "\(periodValue) \(localizedUnit)"
        let priceDisplay = (paymentMode == "payAsYouGo" && periodCount > 1)
            ? "\(localizedPrice) / \(baseDuration)"
            : localizedPrice
        let duration = periodCount > 1 ? "\(periodCount)× \(baseDuration)" : baseDuration
        return t.introSummaryFormat
            .replacingOccurrences(of: "{mode}", with: localizedMode)
            .replacingOccurrences(of: "{price}", with: priceDisplay)
            .replacingOccurrences(of: "{duration}", with: duration)
    }

    static func introIneligible(language: String) -> String {
        table(for: language).introIneligible
    }

    static func promoOffersCount(_ count: Int, language: String) -> String {
        table(for: language).promoOffersCount.replacingOccurrences(of: "{count}", with: String(count))
    }
}
