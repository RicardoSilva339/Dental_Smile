import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path_provider/path_provider.dart';
import 'package:printing/printing.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'api_service.dart';
import 'adjust_smile_screen.dart';

final Map<int, List<dynamic>> _kChipsPorNota = {
  1: [
    {'codigo': 'ARTEFATO_FACIAL', 'label': 'Alterou rosto/barba'},
    {'codigo': 'DIASTEMA_ABERTO', 'label': 'Diastema aberto'},
    {'codigo': 'COR_FORA_BL', 'label': 'Cor fora da escala BL'},
    {'codigo': 'QUALIDADE_IMAGEM', 'label': 'Qualidade ruim'},
  ],
  2: [
    {'codigo': 'DIASTEMA_ABERTO', 'label': 'Diastema não fechou'},
    {'codigo': 'NAO_COBRIU_FALHA', 'label': 'Não cobriu dente faltante'},
    {'codigo': 'COR_FORA_BL', 'label': 'Cor fora da escala BL'},
    {'codigo': 'ARTEFATO_FACIAL', 'label': 'Alterou rosto/barba'},
  ],
  3: [
    {'codigo': 'DIASTEMA_PARCIAL', 'label': 'Diastema fechou parcialmente'},
    {'codigo': 'NAO_AUMENTOU_DENTES', 'label': 'Não aumentou os dentes'},
    {'codigo': 'NAO_COBRIU_FALHA', 'label': 'Faltou cobrir dente faltante'},
    {'codigo': 'COR_IMPRECISA', 'label': 'Coloração imprecisa'},
  ],
  4: [
    {'codigo': 'POUCO_AUMENTO_DENTES', 'label': 'Aumentou pouco os dentes'},
    {'codigo': 'AJUSTE_ALINHAMENTO', 'label': 'Ajustar alinhamento fino'},
    {'codigo': 'AJUSTE_CONTORNO', 'label': 'Refinar contorno incisal'},
    {'codigo': 'TEXTURA_DENTE', 'label': 'Textura / brilho dental'},
  ],
};

class CompareScreen extends StatefulWidget {
  const CompareScreen({super.key});

  @override
  State<CompareScreen> createState() => _CompareScreenState();
}

class _CompareScreenState extends State<CompareScreen>
    with TickerProviderStateMixin {
  double _sliderValue = 0.5; // 0.0 = Original, 1.0 = Com IA
  bool _isSideBySide = false; // false = Deslizante | true = Superior/Inferior (com pinca)
  bool _isAutoSliding = false; // Movimento automatico apenas no modo Deslizante
  int _activePointers = 0; // Conta dedos ativos para travar scroll durante pinca

  final TransformationController _beforeZoomController =
  TransformationController();
  final TransformationController _afterZoomController =
  TransformationController();

  final TextEditingController _notesController = TextEditingController();

  String? _originalPath;
  String? _processedPath;
  String? _selectedColor;
  String? _selectedShape;
  String? _simulationId;
  String? _simulationDate;
  String? _userEmail;

  // Metadados do backend para curadoria (PostgreSQL)
  int? _backendSimulacaoId;
  int? _seedUsada;
  String? _casoReferencia;
  String? _promptVersion;
  String? _promptHash;
  String? _resolution;

  // Estado da avaliacao de curadoria (1 a 5 estrelas + motivo contextual)
  int? _notaCuradoria;
  String? _motivoCuradoria;
  bool _enviandoAvaliacao = false;
  bool _avaliacaoEnviada = false;

  bool _isInit = true;
  bool _idInicializado = false;
  bool _salvouAutomatico = false;
  bool _saindoPeloPopScope = false;

  OverlayEntry? _tipOverlayEntry;
  Timer? _tipDismissTimer;

  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;

  late final AnimationController _autoSlideController;
  late final Animation<double> _autoSlideAnimation;

  static const String _kHideHistoryPdfTipKey = 'ocultar_aviso_historico';
  static const String _kCuradorEmail = 'ricardodasilva339@gmail.com';

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);

    _pulseAnimation = Tween<double>(begin: 0.75, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );

    _autoSlideController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );

    _autoSlideAnimation = Tween<double>(begin: 0.12, end: 0.88).animate(
      CurvedAnimation(parent: _autoSlideController, curve: Curves.easeInOut),
    )..addListener(() {
      if (_isAutoSliding && !_isSideBySide && mounted) {
        setState(() {
          _sliderValue = _autoSlideAnimation.value;
        });
      }
    });
  }

  bool get _exibirPainelCuradoria {
    final emailNorm = (_userEmail ?? '').trim().toLowerCase();
    return emailNorm == _kCuradorEmail && _backendSimulacaoId != null;
  }

  String _classificarResultadoPorNota(int nota) {
    if (nota >= 5) return 'EXCELENTE';
    if (nota == 4) return 'BOA';
    if (nota == 3) return 'MEDIA';
    return 'RUIM';
  }

  String _tituloFaixaNota(int nota) {
    switch (nota) {
      case 5:
        return '5★ Excelente — Cumpriu todo o prompt';
      case 4:
        return '4★ Boa — Faltou um detalhe para 5★:';
      case 3:
        return '3★ Média — O que comprometeu o resultado?';
      case 2:
        return '2★ Ruim — Qual foi o problema principal?';
      default:
        return '1★ Muito Ruim — Qual foi a falha grave?';
    }
  }

  Future<void> _enviarAvaliacaoCuradoria(int nota, {String? motivo}) async {
    if (_backendSimulacaoId == null || _enviandoAvaliacao) return;

    final resultadoStr = _classificarResultadoPorNota(nota);
    final motivoFinal = (nota == 5) ? null : motivo;

    setState(() {
      _notaCuradoria = nota;
      _motivoCuradoria = motivoFinal;
      _enviandoAvaliacao = true;
    });

    final resp = await ApiService.avaliarSimulacao(
      simulacaoId: _backendSimulacaoId,
      notaQualidade: nota,
      resultado: resultadoStr,
      motivoRuim: motivoFinal,
    );

    if (!mounted) return;

    final ok = resp is Map && resp['success'] == true;
    setState(() {
      _enviandoAvaliacao = false;
      if (ok) {
        _avaliacaoEnviada = true;
      }
    });

    if (ok) {
      final notaAtual = _notesController.text.trim().isEmpty
          ? 'Sem observações'
          : _notesController.text.trim();
      await _salvarNoHistorico(notaAtual);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            motivoFinal != null
                ? 'Curadoria salva: $nota★ ($resultadoStr • $motivoFinal)'
                : 'Curadoria salva: $nota★ ($resultadoStr)',
          ),
          backgroundColor:
          nota >= 4 ? Colors.green.shade700 : Colors.orange.shade800,
          duration: const Duration(seconds: 2),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            resp is Map && resp['error'] != null
                ? resp['error'].toString()
                : 'Não foi possível enviar a avaliação.',
          ),
          backgroundColor: Colors.redAccent,
        ),
      );
    }
  }

  void _selecionarEstrelaCuradoria(int nota) {
    setState(() {
      _notaCuradoria = nota;
      if (nota == 5) {
        _motivoCuradoria = null;
      } else {
        final opcoes = _kChipsPorNota[nota] ?? const [];
        final aindaValido = opcoes.any((c) => c['codigo'] == _motivoCuradoria);
        if (!aindaValido) {
          _motivoCuradoria = null;
        }
      }
    });

    _enviarAvaliacaoCuradoria(nota, motivo: _motivoCuradoria);
  }

  void _ativarAutoSlide() {
    if (_isSideBySide) return;
    setState(() => _isAutoSliding = true);
    _autoSlideController.repeat(reverse: true);
  }

  void _pausarAutoSlide() {
    if (!_isAutoSliding && !_autoSlideController.isAnimating) return;
    _autoSlideController.stop();
    if (mounted) {
      setState(() => _isAutoSliding = false);
    }
  }

  void _alternarAutoSlide() {
    if (_isAutoSliding) {
      _pausarAutoSlide();
    } else {
      _ativarAutoSlide();
    }
  }

  void _alternarModoVisualizacao(bool empilhadoComPinca) {
    if (empilhadoComPinca) {
      _pausarAutoSlide();
    } else {
      _beforeZoomController.value = Matrix4.identity();
      _afterZoomController.value = Matrix4.identity();
      _activePointers = 0;
    }
    setState(() {
      _isSideBySide = empilhadoComPinca;
    });
  }

  Future<Box> _obterBoxSimulacoes() async {
    if (Hive.isBoxOpen('simulacoes')) {
      return Hive.box('simulacoes');
    }
    return await Hive.openBox('simulacoes');
  }

  Future<Box> _obterBoxUsuario() async {
    if (Hive.isBoxOpen('box_usuario')) {
      return Hive.box('box_usuario');
    }
    return await Hive.openBox('box_usuario');
  }

  Future<String> _gerarProximoIdSimulacao() async {
    final boxUser = await _obterBoxUsuario();
    final int ultimoId =
    (boxUser.get('ultimo_id_simulacao', defaultValue: 100) as int);
    final int proximoId = ultimoId < 100 ? 101 : ultimoId + 1;
    await boxUser.put('ultimo_id_simulacao', proximoId);
    return 'DS-$proximoId';
  }

  Future<void> _prepararNovoIdUnico() async {
    if (_idInicializado) return;
    _idInicializado = true;
    final novoId = await _gerarProximoIdSimulacao();
    if (mounted) {
      setState(() {
        _simulationId = novoId;
      });
    }
    await _executarSalvamentoAutomaticoInicial();
  }

  Future<void> _executarSalvamentoAutomaticoInicial() async {
    if (_salvouAutomatico) return;
    if (_processedPath == null || _processedPath!.isEmpty) return;

    final notaInicial = _notesController.text.trim().isEmpty
        ? 'Sem observações'
        : _notesController.text.trim();

    await _salvarNoHistorico(notaInicial);
    _salvouAutomatico = true;

    if (mounted) {
      await _exibirAvisoHistorico5Segundos();
    }
  }

  Future<void> _garantirSalvoAntesDeSair() async {
    if (_processedPath == null || _processedPath!.isEmpty) return;
    if (_simulationId == null || _simulationId!.isEmpty) {
      _simulationId = await _gerarProximoIdSimulacao();
    }
    final notaAtual = _notesController.text.trim().isEmpty
        ? 'Sem observações'
        : _notesController.text.trim();
    await _salvarNoHistorico(notaAtual);
    _salvouAutomatico = true;
  }

  Future<void> _exibirAvisoHistorico5Segundos() async {
    final boxUser = await _obterBoxUsuario();
    final bool ocultarAviso =
    (boxUser.get(_kHideHistoryPdfTipKey, defaultValue: false) as bool);

    if (ocultarAviso || !mounted) return;

    _removerAvisoHistorico();

    bool dontShowAgain = false;
    final overlay = Overlay.of(context);

    void fecharAviso() {
      _tipDismissTimer?.cancel();
      _tipDismissTimer = null;
      if (_tipOverlayEntry != null && _tipOverlayEntry!.mounted) {
        _tipOverlayEntry!.remove();
      }
      _tipOverlayEntry = null;
    }

    _tipOverlayEntry = OverlayEntry(
      builder: (ctx) {
        return Positioned(
          left: 16,
          right: 16,
          bottom: 20,
          child: StatefulBuilder(
            builder: (ctx, setBannerState) {
              return AnimatedBuilder(
                animation: _pulseAnimation,
                builder: (ctx, child) {
                  final alpha = _pulseAnimation.value;
                  return Material(
                    elevation: 10,
                    borderRadius: BorderRadius.circular(14),
                    color: const Color(0xFF1E293B),
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: Colors.redAccent.withOpacity(alpha),
                          width: 2.0,
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
                      child: child,
                    ),
                  );
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        FadeTransition(
                          opacity: _pulseAnimation,
                          child: const Icon(
                            Icons.notifications_active,
                            color: Colors.redAccent,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Salvo no histórico! Você pode gerar o PDF posteriormente.',
                            style: TextStyle(
                              color: Colors.redAccent,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: fecharAviso,
                          icon: const Icon(
                            Icons.close,
                            color: Colors.white70,
                            size: 18,
                          ),
                        ),
                      ],
                    ),
                    InkWell(
                      onTap: () async {
                        final novoValor = !dontShowAgain;
                        setBannerState(() {
                          dontShowAgain = novoValor;
                        });
                        await boxUser.put(_kHideHistoryPdfTipKey, novoValor);
                        if (novoValor) {
                          _tipDismissTimer?.cancel();
                          _tipDismissTimer = Timer(
                            const Duration(milliseconds: 500),
                            fecharAviso,
                          );
                        }
                      },
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Checkbox(
                            value: dontShowAgain,
                            activeColor: Colors.redAccent,
                            side: const BorderSide(color: Colors.white70),
                            visualDensity: VisualDensity.compact,
                            onChanged: (val) async {
                              final marcado = val ?? false;
                              setBannerState(() {
                                dontShowAgain = marcado;
                              });
                              await boxUser.put(_kHideHistoryPdfTipKey, marcado);
                              if (marcado) {
                                _tipDismissTimer?.cancel();
                                _tipDismissTimer = Timer(
                                  const Duration(milliseconds: 500),
                                  fecharAviso,
                                );
                              }
                            },
                          ),
                          const Text(
                            'Não mostrar novamente',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );

    overlay.insert(_tipOverlayEntry!);
    _tipDismissTimer = Timer(const Duration(seconds: 5), fecharAviso);
  }

  void _removerAvisoHistorico() {
    _tipDismissTimer?.cancel();
    _tipDismissTimer = null;
    if (_tipOverlayEntry != null && _tipOverlayEntry!.mounted) {
      _tipOverlayEntry!.remove();
    }
    _tipOverlayEntry = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_isInit) {
      final args = ModalRoute.of(context)?.settings.arguments;
      String? idRecebido;

      if (args is Map<String, dynamic>) {
        _originalPath = args['originalPath'] ?? args['original'];
        _processedPath = args['processedPath'] ??
            args['processed'] ??
            args['image'] ??
            args['resultPath'];

        _selectedColor = args['color'] ?? 'BL3';
        _selectedShape = args['shape'] ?? 'Natural';
        idRecebido = args['simulationId'] as String?;

        final rawBackendId = args['simulacao_id'] ?? args['backendSimulacaoId'];
        if (rawBackendId is int) {
          _backendSimulacaoId = rawBackendId;
        } else if (rawBackendId != null) {
          _backendSimulacaoId = int.tryParse(rawBackendId.toString());
        }

        final rawSeed = args['seed_usada'] ?? args['seedUsada'];
        if (rawSeed is int) {
          _seedUsada = rawSeed;
        } else if (rawSeed != null) {
          _seedUsada = int.tryParse(rawSeed.toString());
        }

        _casoReferencia =
            (args['caso_referencia'] ?? args['casoReferencia'])?.toString();
        _promptVersion =
            (args['prompt_version'] ?? args['promptVersion'])?.toString();
        _promptHash = (args['prompt_hash'] ?? args['promptHash'])?.toString();
        _resolution = args['resolution']?.toString();

        final rawNota = args['nota_qualidade'] ?? args['notaCuradoria'];
        if (rawNota is int) {
          _notaCuradoria = rawNota;
          _avaliacaoEnviada = true;
        }
        _motivoCuradoria =
            (args['motivo_ruim'] ?? args['motivoCuradoria'])?.toString();

        final rawDate = args['date'] ?? args['createdAt'] ?? args['dataHora'];
        if (rawDate != null && rawDate.toString().trim().isNotEmpty) {
          _simulationDate = rawDate.toString().trim();
        }

        _userEmail = args['userEmail'];

        final existingNotes = args['notes'] ?? args['note'];
        if (existingNotes != null) {
          _notesController.text = existingNotes;
        }
      }

      if (_simulationDate == null || _simulationDate!.isEmpty) {
        _simulationDate = DateTime.now().toIso8601String();
      }

      if (_userEmail == null || _userEmail!.isEmpty) {
        if (Hive.isBoxOpen('box_usuario')) {
          _userEmail =
          Hive.box('box_usuario').get('email', defaultValue: '') as String;
        }
      }

      if (idRecebido != null && idRecebido.trim().isNotEmpty) {
        _simulationId = idRecebido.trim();
        _idInicializado = true;
        _salvouAutomatico = true;
      } else {
        _prepararNovoIdUnico();
      }

      _isInit = false;
    }
  }

  @override
  void dispose() {
    _removerAvisoHistorico();
    _autoSlideController.dispose();
    _pulseController.dispose();
    _beforeZoomController.dispose();
    _afterZoomController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  String _formatarDataHoraSimulacao(String? dataIsoOuTexto) {
    if (dataIsoOuTexto != null && dataIsoOuTexto.trim().isNotEmpty) {
      final texto = dataIsoOuTexto.trim();
      final parsed = DateTime.tryParse(texto);
      if (parsed != null) {
        final local = parsed.toLocal();
        final dia = local.day.toString().padLeft(2, '0');
        final mes = local.month.toString().padLeft(2, '0');
        final ano = local.year.toString();
        final hora = local.hour.toString().padLeft(2, '0');
        final min = local.minute.toString().padLeft(2, '0');
        return '$dia/$mes/$ano às $hora:$min';
      }
      return texto;
    }

    final now = DateTime.now();
    return "${now.day.toString().padLeft(2, '0')}/${now.month.toString().padLeft(2, '0')}/${now.year} às ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
  }

  String _obterNomeEscalaBleach(String? corCodigo) {
    if (corCodigo == null) return 'Natural';
    final codigo = corCodigo.toUpperCase().trim();
    if (codigo.contains('BL1') || codigo.contains('ULTRA')) return 'BL1 - Ultra';
    if (codigo.contains('BL2') || codigo.contains('INTENSO')) return 'BL2 - Intenso';
    if (codigo.contains('BL3') || codigo.contains('NATURAL')) return 'BL3 - Natural';
    if (codigo.contains('BL4') || codigo.contains('SUAVE')) return 'BL4 - Suave';
    return corCodigo;
  }

  Future<pw.MemoryImage?> _carregarImagemSegura(String? path) async {
    if (path == null || path.isEmpty) return null;
    try {
      final file = File(path);
      if (file.existsSync()) {
        final bytes = await file.readAsBytes();
        return pw.MemoryImage(bytes);
      }
    } catch (e) {
      debugPrint('Erro ao carregar imagem para o PDF: $e');
    }
    return null;
  }

  Future<String?> _salvarImagemPermanente(
      String? caminhoTemporario, String prefixoId) async {
    if (caminhoTemporario == null || caminhoTemporario.isEmpty) return null;
    try {
      final arquivoTemp = File(caminhoTemporario);
      if (!arquivoTemp.existsSync()) return caminhoTemporario;

      if (caminhoTemporario.contains('DentalSmileHistorico')) {
        return caminhoTemporario;
      }

      final diretorioApp = await getApplicationDocumentsDirectory();
      final caminhoAppPath = diretorioApp.path;
      final pastaDestino = Directory('$caminhoAppPath/DentalSmileHistorico');

      if (!await pastaDestino.exists()) {
        await pastaDestino.create(recursive: true);
      }

      final extensao = pathExtensao(caminhoTemporario);
      final caminhoFinal =
          '${pastaDestino.path}/${prefixoId}_${DateTime.now().millisecondsSinceEpoch}.$extensao';

      await arquivoTemp.copy(caminhoFinal);
      return caminhoFinal;
    } catch (e) {
      debugPrint('Erro ao tornar imagem permanente: $e');
      return caminhoTemporario;
    }
  }

  String pathExtensao(String path) {
    try {
      return path.split('.').last;
    } catch (_) {
      return 'jpg';
    }
  }

  Future<pw.Document> _gerarDocumentoPdf({
    required String? originalPath,
    required String? adjustedPath,
    String? color,
    String? shape,
    String? note,
    String? simulationId,
    String? simulationDate,
  }) async {
    final pdf = pw.Document();

    final beforeImage = await _carregarImagemSegura(originalPath);
    final afterImage = await _carregarImagemSegura(adjustedPath);

    final corFormatada = _obterNomeEscalaBleach(color);
    final dataHoraFormatada =
    _formatarDataHoraSimulacao(simulationDate ?? _simulationDate);

    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(32),
        build: (ctx) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      'Relatório de Simulação - Dental Smile',
                      style: pw.TextStyle(
                          fontSize: 18, fontWeight: pw.FontWeight.bold),
                    ),
                    pw.SizedBox(height: 4),
                    pw.Text(
                      'ID da Simulação: ${simulationId ?? "DS-101"}',
                      style: const pw.TextStyle(
                          fontSize: 10, color: PdfColors.grey700),
                    ),
                    pw.Text(
                      'Data: $dataHoraFormatada',
                      style: const pw.TextStyle(
                          fontSize: 10, color: PdfColors.grey700),
                    ),
                  ],
                ),
              ],
            ),
            pw.Divider(height: 16, thickness: 1, color: PdfColors.grey400),
            pw.Text(
              'Parâmetros do Planejamento:',
              style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold),
            ),
            pw.SizedBox(height: 4),
            pw.Text('- Cor / Escala: $corFormatada',
                style: const pw.TextStyle(fontSize: 10)),
            pw.Text('- Observações do Dentista: ${note ?? 'Sem observações'}',
                style: const pw.TextStyle(fontSize: 10)),
            pw.SizedBox(height: 12),
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceAround,
              children: [
                if (beforeImage != null)
                  pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.center,
                    children: [
                      pw.Text("Antes (Original)",
                          style: pw.TextStyle(
                              fontWeight: pw.FontWeight.bold, fontSize: 11)),
                      pw.SizedBox(height: 4),
                      pw.Image(beforeImage,
                          width: 160, height: 190, fit: pw.BoxFit.contain),
                    ],
                  ),
                if (afterImage != null)
                  pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.center,
                    children: [
                      pw.Text("Depois (Simulação IA)",
                          style: pw.TextStyle(
                              fontWeight: pw.FontWeight.bold, fontSize: 11)),
                      pw.SizedBox(height: 4),
                      pw.Image(afterImage,
                          width: 160, height: 190, fit: pw.BoxFit.contain),
                    ],
                  ),
              ],
            ),
            pw.SizedBox(height: 12),
            pw.Container(
              padding: const pw.EdgeInsets.all(8),
              decoration: const pw.BoxDecoration(
                color: PdfColors.grey200,
                borderRadius: pw.BorderRadius.all(pw.Radius.circular(6)),
              ),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(
                    'Observação Importante:',
                    style: pw.TextStyle(
                        fontSize: 9,
                        fontWeight: pw.FontWeight.bold,
                        color: PdfColors.grey900),
                  ),
                  pw.SizedBox(height: 2),
                  pw.Text(
                    'Esta imagem representa apenas uma simulação digital com finalidade ilustrativa e não garante o resultado clínico final do tratamento odontológico. O resultado real pode variar de acordo com as condições clínicas, planejamento profissional e execução do tratamento.',
                    style:
                    const pw.TextStyle(fontSize: 8, color: PdfColors.grey700),
                  ),
                ],
              ),
            ),
            pw.Spacer(),
            pw.Divider(height: 10, thickness: 0.5, color: PdfColors.grey400),
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  'Dental Smile © 2026',
                  style: pw.TextStyle(
                      fontSize: 9,
                      fontWeight: pw.FontWeight.bold,
                      color: PdfColors.grey600),
                ),
                pw.Text(
                  'Documento gerado digitalmente',
                  style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey500),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    return pdf;
  }

  Future<void> _salvarNoHistorico(String noteText) async {
    final box = await _obterBoxSimulacoes();
    final boxUser = await _obterBoxUsuario();

    final String emailDono = (_userEmail != null && _userEmail!.isNotEmpty)
        ? _userEmail!
        : (boxUser.get('email', defaultValue: '') as String);

    final idSimulacao = (_simulationId != null && _simulationId!.isNotEmpty)
        ? _simulationId!
        : await _gerarProximoIdSimulacao();

    _simulationId = idSimulacao;

    final dataHoraRegistro =
    (_simulationDate != null && _simulationDate!.isNotEmpty)
        ? _simulationDate!
        : DateTime.now().toIso8601String();
    _simulationDate = dataHoraRegistro;

    final caminhoOriginalPerm =
    await _salvarImagemPermanente(_originalPath, '${idSimulacao}_orig');
    final caminhoProcessadoPerm =
    await _salvarImagemPermanente(_processedPath, '${idSimulacao}_proc');

    final simulationData = {
      'simulationId': idSimulacao,
      'date': dataHoraRegistro,
      'originalPath': caminhoOriginalPerm,
      'processedPath': caminhoProcessadoPerm,
      'color': _selectedColor,
      'shape': _selectedShape,
      'notes': noteText,
      'userEmail': emailDono,
      if (_backendSimulacaoId != null) 'backendSimulacaoId': _backendSimulacaoId,
      if (_seedUsada != null) 'seedUsada': _seedUsada,
      if (_casoReferencia != null) 'casoReferencia': _casoReferencia,
      if (_promptVersion != null) 'promptVersion': _promptVersion,
      if (_promptHash != null) 'promptHash': _promptHash,
      if (_resolution != null) 'resolution': _resolution,
      if (_notaCuradoria != null) 'notaCuradoria': _notaCuradoria,
      if (_motivoCuradoria != null) 'motivoCuradoria': _motivoCuradoria,
    };

    int? indiceExistente;
    for (int i = 0; i < box.length; i++) {
      final item = box.getAt(i);
      if (item is Map && item['simulationId']?.toString() == idSimulacao) {
        indiceExistente = i;
        break;
      }
    }

    if (indiceExistente != null) {
      await box.putAt(indiceExistente, simulationData);
    } else {
      await box.add(simulationData);
    }
  }

  void _abrirPreviewPdf() async {
    _pausarAutoSlide();
    _removerAvisoHistorico();

    final noteText = _notesController.text.trim().isEmpty
        ? 'Sem observações'
        : _notesController.text.trim();

    await _salvarNoHistorico(noteText);
    _salvouAutomatico = true;

    if (!mounted) return;

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => Scaffold(
          backgroundColor: Colors.white,
          appBar: AppBar(
            title: const Text('Pré-visualização do Relatório'),
            backgroundColor: const Color(0xFF5C6BC0),
            foregroundColor: Colors.white,
          ),
          body: PdfPreview(
            build: (format) async {
              final doc = await _gerarDocumentoPdf(
                originalPath: _originalPath,
                adjustedPath: _processedPath,
                color: _selectedColor,
                shape: _selectedShape,
                note: noteText,
                simulationId: _simulationId,
                simulationDate: _simulationDate,
              );
              return doc.save();
            },
            allowSharing: true,
            allowPrinting: true,
            canChangeOrientation: false,
            canChangePageFormat: false,
            pdfFileName:
            'Relatorio_Dental_Smile_${_simulationId ?? "simulacao"}.pdf',
          ),
        ),
      ),
    );

    if (!mounted) return;
    Navigator.pushNamedAndRemoveUntil(context, '/', (route) => false);
  }

  Widget _buildCardCuradoriaLab() {
    final opcoesChips = (_notaCuradoria != null && _notaCuradoria! < 5)
        ? (_kChipsPorNota[_notaCuradoria!] ?? const [])
        : const <dynamic>[];

    final Color corBorda = _notaCuradoria == null
        ? const Color(0xFF5C6BC0).withOpacity(0.35)
        : (_notaCuradoria! >= 4
        ? Colors.green.shade600
        : (_notaCuradoria == 3
        ? Colors.amber.shade700
        : Colors.redAccent));

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF4F6FB),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: corBorda, width: 1.4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.science_outlined,
                  size: 18, color: Color(0xFF5C6BC0)),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Curadoria IA (Banco de Dados)',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF1E293B),
                  ),
                ),
              ),
              if (_enviandoAvaliacao)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else if (_avaliacaoEnviada)
                Container(
                  padding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.green.shade100,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'Salvo #$_backendSimulacaoId',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Colors.green.shade800,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Seed: ${_seedUsada ?? "-"}  •  Hash: ${_promptHash ?? "-"}  •  ${_resolution ?? "4 MP"}${_casoReferencia != null && _casoReferencia!.isNotEmpty ? "  •  $_casoReferencia" : ""}',
            style: const TextStyle(
              fontSize: 11.5,
              color: Colors.black54,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: List.generate(5, (index) {
              final estrela = index + 1;
              final ativa =
                  _notaCuradoria != null && estrela <= _notaCuradoria!;
              return InkWell(
                borderRadius: BorderRadius.circular(24),
                onTap: _enviandoAvaliacao
                    ? null
                    : () => _selecionarEstrelaCuradoria(estrela),
                child: Padding(
                  padding:
                  const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Column(
                    children: [
                      Icon(
                        ativa ? Icons.star_rounded : Icons.star_border_rounded,
                        size: 36,
                        color: ativa
                            ? (estrela >= 4
                            ? Colors.amber.shade600
                            : (_notaCuradoria == 3
                            ? Colors.orange.shade600
                            : Colors.redAccent))
                            : Colors.grey.shade400,
                      ),
                      Text(
                        '$estrela★',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight:
                          ativa ? FontWeight.w700 : FontWeight.w500,
                          color: ativa ? Colors.black87 : Colors.black45,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }),
          ),
          if (_notaCuradoria != null) ...[
            const SizedBox(height: 8),
            Text(
              _tituloFaixaNota(_notaCuradoria!),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: _notaCuradoria == 5
                    ? Colors.green.shade800
                    : (_notaCuradoria == 4
                    ? Colors.indigo.shade800
                    : Colors.red.shade800),
              ),
            ),
          ],
          if (opcoesChips.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: opcoesChips.map((chip) {
                final codigo = chip['codigo']!;
                final label = chip['label']!;
                final selecionado = _motivoCuradoria == codigo;
                return ChoiceChip(
                  label: Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: selecionado ? Colors.white : Colors.black87,
                    ),
                  ),
                  selected: selecionado,
                  selectedColor: _notaCuradoria == 4
                      ? const Color(0xFF5C6BC0)
                      : (_notaCuradoria == 3
                      ? Colors.orange.shade700
                      : Colors.redAccent),
                  backgroundColor: Colors.white,
                  side: BorderSide(
                    color: selecionado ? Colors.transparent : Colors.black26,
                  ),
                  onSelected: _enviandoAvaliacao
                      ? null
                      : (_) {
                    _enviarAvaliacaoCuradoria(
                      _notaCuradoria!,
                      motivo: codigo,
                    );
                  },
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildModoDeslizante(File? originalFile, File? processedFile) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 380, maxWidth: 380),
      child: AspectRatio(
        aspectRatio: 1 / 1,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final containerWidth = constraints.maxWidth;
            final containerHeight = constraints.maxHeight;

            return GestureDetector(
              onPanDown: (_) => _pausarAutoSlide(),
              onPanUpdate: (details) {
                _pausarAutoSlide();
                setState(() {
                  _sliderValue += details.delta.dx / containerWidth;
                  if (_sliderValue < 0.0) _sliderValue = 0.0;
                  if (_sliderValue > 1.0) _sliderValue = 1.0;
                });
              },
              onTapDown: (details) {
                _pausarAutoSlide();
                final localX = details.localPosition.dx;
                setState(() {
                  _sliderValue = (localX / containerWidth).clamp(0.0, 1.0);
                });
              },
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  color: Colors.black,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.12),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (processedFile != null && processedFile.existsSync())
                        Image.file(
                          processedFile,
                          fit: BoxFit.cover,
                          alignment: Alignment.center,
                        )
                      else
                        const Center(
                          child: Text(
                            'Erro ao carregar imagem processada',
                            style: TextStyle(color: Colors.white),
                          ),
                        ),
                      if (originalFile != null && originalFile.existsSync())
                        Align(
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: _sliderValue,
                            alignment: Alignment.topLeft,
                            child: ClipRect(
                              child: OverflowBox(
                                alignment: Alignment.topLeft,
                                minWidth: containerWidth,
                                maxWidth: containerWidth,
                                minHeight: containerHeight,
                                maxHeight: containerHeight,
                                child: Image.file(
                                  originalFile,
                                  width: containerWidth,
                                  height: containerHeight,
                                  fit: BoxFit.cover,
                                  alignment: Alignment.center,
                                ),
                              ),
                            ),
                          ),
                        ),
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: (containerWidth * _sliderValue) - 1.5,
                        child: Container(
                          width: 3,
                          color: Colors.white,
                          child: Stack(
                            alignment: Alignment.center,
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                height: 38,
                                width: 38,
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  shape: BoxShape.circle,
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withOpacity(0.3),
                                      blurRadius: 6,
                                    ),
                                  ],
                                ),
                                child: const Icon(
                                  Icons.compare_arrows,
                                  size: 22,
                                  color: Colors.indigo,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Positioned(
                        top: 12,
                        left: 12,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.65),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'Original',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 12,
                        right: 12,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.indigo.withOpacity(0.85),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Text(
                            'Com IA',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildCardZoomPinca({
    required File? file,
    required TransformationController controller,
    required String badgeTexto,
    required Color badgeCor,
    required String erroTexto,
  }) {
    return Container(
      height: 300,
      width: double.infinity,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: Colors.black,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.12),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ClipRect(
              child: InteractiveViewer(
                transformationController: controller,
                panEnabled: true,
                scaleEnabled: true,
                minScale: 1.0,
                maxScale: 4.5,
                boundaryMargin: EdgeInsets.zero,
                child: Center(
                  child: (file != null && file.existsSync())
                      ? Image.file(
                    file,
                    fit: BoxFit.contain,
                    alignment: Alignment.center,
                  )
                      : Padding(
                    padding: const EdgeInsets.all(8.0),
                    child: Text(
                      erroTexto,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              left: 8,
              child: IgnorePointer(
                child: Container(
                  padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: badgeCor,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    badgeTexto,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: Material(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(20),
                child: InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => controller.value = Matrix4.identity(),
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(
                      Icons.refresh,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModoLadoALado(File? originalFile, File? processedFile) {
    return Column(
      children: [
        _buildCardZoomPinca(
          file: originalFile,
          controller: _beforeZoomController,
          badgeTexto: 'Antes (Original)',
          badgeCor: Colors.black.withOpacity(0.75),
          erroTexto: 'Erro ao carregar original',
        ),
        const SizedBox(height: 12),
        _buildCardZoomPinca(
          file: processedFile,
          controller: _afterZoomController,
          badgeTexto: 'Depois (Com IA)',
          badgeCor: Colors.indigo.withOpacity(0.88),
          erroTexto: 'Erro ao carregar simulação',
        ),
        const SizedBox(height: 8),
        const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.pinch_outlined, size: 15, color: Colors.black54),
            SizedBox(width: 6),
            Flexible(
              child: Text(
                'Pinça com 2 dedos em cima ou embaixo para ampliar; use a setinha para voltar ao normal',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 11.5,
                  color: Colors.black87,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final originalFile = (_originalPath != null && _originalPath!.isNotEmpty)
        ? File(_originalPath!)
        : null;
    final processedFile =
    (_processedPath != null && _processedPath!.isNotEmpty)
        ? File(_processedPath!)
        : null;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || _saindoPeloPopScope) return;
        _saindoPeloPopScope = true;
        _pausarAutoSlide();
        _removerAvisoHistorico();
        await _garantirSalvoAntesDeSair();
        if (!mounted) return;
        Navigator.of(context).pop(result);
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          title: const Text('Resultado da Simulação'),
          backgroundColor: const Color(0xFF5C6BC0),
          foregroundColor: Colors.white,
          actions: [
            IconButton(
              icon: const Icon(Icons.home),
              onPressed: () async {
                _pausarAutoSlide();
                _removerAvisoHistorico();
                await _garantirSalvoAntesDeSair();
                if (!mounted) return;
                Navigator.pushNamedAndRemoveUntil(context, '/', (route) => false);
              },
            ),
          ],
        ),
        body: SafeArea(
          child: Listener(
            onPointerDown: (_) {
              _activePointers++;
              if (_activePointers >= 2 && mounted) {
                setState(() {});
              }
            },
            onPointerUp: (_) {
              _activePointers = (_activePointers - 1).clamp(0, 10);
              if (_activePointers < 2 && mounted) {
                setState(() {});
              }
            },
            onPointerCancel: (_) {
              _activePointers = (_activePointers - 1).clamp(0, 10);
              if (_activePointers < 2 && mounted) {
                setState(() {});
              }
            },
            child: SingleChildScrollView(
              physics: (_isSideBySide && _activePointers >= 2)
                  ? const NeverScrollableScrollPhysics()
                  : const ClampingScrollPhysics(),
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (_simulationId != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF5C6BC0).withOpacity(0.1),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        'ID: $_simulationId',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF5C6BC0)),
                      ),
                    ),
                  const SizedBox(height: 12),

                  // Alternancia entre Deslizante e Empilhado (Antes em cima / Depois embaixo)
                  Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF3F4F6),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.black12),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: ChoiceChip(
                            labelPadding:
                            const EdgeInsets.symmetric(horizontal: 6),
                            label: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.compare_arrows, size: 16),
                                SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    'Deslizante',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12.5),
                                  ),
                                ),
                              ],
                            ),
                            selected: !_isSideBySide,
                            selectedColor: const Color(0xFF5C6BC0),
                            labelStyle: TextStyle(
                              color:
                              !_isSideBySide ? Colors.white : Colors.black87,
                              fontWeight: FontWeight.w600,
                            ),
                            iconTheme: IconThemeData(
                              color:
                              !_isSideBySide ? Colors.white : Colors.black87,
                            ),
                            onSelected: (_) =>
                                _alternarModoVisualizacao(false),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ChoiceChip(
                            labelPadding:
                            const EdgeInsets.symmetric(horizontal: 6),
                            label: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.view_agenda_outlined, size: 16),
                                SizedBox(width: 5),
                                Flexible(
                                  child: Text(
                                    'Cima / Baixo',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12.5),
                                  ),
                                ),
                              ],
                            ),
                            selected: _isSideBySide,
                            selectedColor: const Color(0xFF5C6BC0),
                            labelStyle: TextStyle(
                              color:
                              _isSideBySide ? Colors.white : Colors.black87,
                              fontWeight: FontWeight.w600,
                            ),
                            iconTheme: IconThemeData(
                              color:
                              _isSideBySide ? Colors.white : Colors.black87,
                            ),
                            onSelected: (_) =>
                                _alternarModoVisualizacao(true),
                          ),
                        ),
                      ],
                    ),
                  ),

                  // Controle automatico exclusivo do modo Deslizante
                  if (!_isSideBySide) ...[
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: _isAutoSliding
                                ? const Color(0xFF5C6BC0)
                                : Colors.black87,
                            side: BorderSide(
                              color: _isAutoSliding
                                  ? const Color(0xFF5C6BC0)
                                  : Colors.grey.shade400,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          onPressed: _alternarAutoSlide,
                          icon: Icon(
                            _isAutoSliding
                                ? Icons.pause_circle_outline
                                : Icons.play_circle_outline,
                            size: 18,
                          ),
                          label: Text(
                            _isAutoSliding
                                ? 'Pausar movimento automático'
                                : 'Movimento automático',
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],

                  const SizedBox(height: 12),

                  Center(
                    child: _isSideBySide
                        ? _buildModoLadoALado(originalFile, processedFile)
                        : _buildModoDeslizante(originalFile, processedFile),
                  ),

                  // Painel de Curadoria IA (visivel apenas para ricardodasilva339@gmail.com)
                  if (_exibirPainelCuradoria) ...[
                    const SizedBox(height: 16),
                    _buildCardCuradoriaLab(),
                  ],

                  const SizedBox(height: 16),

                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Padding(
                        padding: EdgeInsets.only(left: 4, bottom: 6),
                        child: Text(
                          'Observações do Dentista',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: Colors.black87,
                          ),
                        ),
                      ),
                      TextField(
                        controller: _notesController,
                        maxLines: 3,
                        decoration: InputDecoration(
                          hintText:
                          'Insira as notas clínicas ou recomendações...',
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: Colors.grey.shade400),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(
                                color: Color(0xFF5C6BC0), width: 1.8),
                          ),
                          filled: true,
                          fillColor: const Color(0xFFF9FAFB),
                        ),
                      ),
                    ],
                  ),

                  const SizedBox(height: 20),

                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () async {
                            _pausarAutoSlide();
                            _removerAvisoHistorico();
                            await _garantirSalvoAntesDeSair();
                            if (!mounted) return;
                            if (_originalPath != null &&
                                _originalPath!.isNotEmpty) {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (context) => AdjustSmileScreen(
                                    image: File(_originalPath!),
                                    userEmail: _userEmail,
                                    initialColor: _selectedColor?.toLowerCase(),
                                  ),
                                ),
                              );
                            } else {
                              Navigator.pop(context);
                            }
                          },
                          icon: const Icon(Icons.tune),
                          label: const Text('Ajustar'),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            backgroundColor: const Color(0xFF5C6BC0),
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: _abrirPreviewPdf,
                          icon: const Icon(Icons.picture_as_pdf),
                          label: const Text('Gerar PDF'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}