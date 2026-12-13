import 'dart:async';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:dental_smile/api_service.dart';
import 'plans_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  // Flag estática: evita verificações pesadas repetidas na mesma sessão
  static bool _jaInicializouSessao = false;

  // Etapas do carrossel de boas-vindas e guia rápido
  static const List _etapasGuia = [
    {
      'icone': Icons.auto_awesome,
      'cor': Color(0xFF5C6BC0),
      'titulo': 'Como obter a simulação perfeita?',
      'destaque': 'Resultados naturais para seus pacientes.',
      'texto':
      'Seguindo estas recomendações simples, os resultados ficam muito mais fiéis e seus pacientes visualizarão com clareza o potencial do tratamento odontológico.',
    },
    {
      'icone': Icons.wb_sunny_outlined,
      'cor': Color(0xFFFFA000),
      'titulo': '1. Boa iluminação',
      'destaque': 'Boa luz, sem sombras.',
      'texto':
      'Tire a foto em ambiente bem iluminado ou com luz natural. A qualidade da iluminação influencia diretamente a tonalidade e o brilho natural dos dentes.',
    },
    {
      'icone': Icons.face_retouching_natural,
      'cor': Color(0xFF00897B),
      'titulo': '2. Rosto e sorriso visíveis',
      'destaque': 'Rosto livre e bem visível.',
      'texto':
      'Mantenha o rosto visível da testa ao queixo, sem cabelos, mãos ou sombras cobrindo a região da boca. Quanto mais nítido o sorriso, mais preciso será o resultado.',
    },
    {
      'icone': Icons.center_focus_strong_outlined,
      'cor': Color(0xFF3949AB),
      'titulo': '3. Enquadramento próximo',
      'destaque': 'Aproxime o zoom do rosto.',
      'texto':
      'Preencha o enquadramento com o rosto do paciente e evite fotos tiradas de muito longe. Detalhes bem definidos garantem um encaixe muito mais realista.',
    },
    {
      'icone': Icons.verified_user_outlined,
      'cor': Color(0xFF303F9F),
      'titulo': 'Privacidade, IA e Teste Grátis',
      'destaque': '100% seguro e com 1 simulação gratuita.',
      'texto':
      'O Dental Smile gera prévias odontológicas com Inteligência Artificial. Suas fotos e resultados não ficam armazenados em nossos servidores após o processamento, jamais serão usados para treinamento de modelos de IA.\n\nCrie seu perfil, confirme o código enviado ao seu e-mail e receba 1 crédito gratuito para realizar seu teste inicial!',
    },
  ];

  int _creditos = 0;
  bool _isLoadingCredits = false;
  Timer? _timerAvisoServidor;
  DateTime? _momentoExibicaoCard;

  // Controlador da animação piscante em vermelho para o aviso de conexão
  late AnimationController _blinkController;
  late Animation<double> _blinkAnimation;

  @override
  void initState() {
    super.initState();

    _blinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);
    _blinkAnimation =
        Tween<double>(begin: 0.35, end: 1.0).animate(_blinkController);

    // Recupera imediatamente o último saldo salvo em cache local para evitar piscar zero
    final boxUser = Hive.box('box_usuario');
    _creditos = boxUser.get('cached_creditos', defaultValue: 0) as int;

    if (!_jaInicializouSessao) {
      _jaInicializouSessao = true;
      _inicializarECarregarCreditos(isInitial: true);
    } else {
      _inicializarECarregarCreditos(isInitial: false);
    }
  }

  @override
  void dispose() {
    _timerAvisoServidor?.cancel();
    _blinkController.dispose();
    super.dispose();
  }

  // Retorna a chave do utilizador logado no Hive (e-mail) ou string vazia se deslogado
  String _obterApiKeyAtual() {
    final boxUser = Hive.box('box_usuario');
    return boxUser.get('email', defaultValue: '') as String;
  }

  // Inicializa e consulta os créditos na nuvem com tolerância de 3 segundos
  Future<void> _inicializarECarregarCreditos({bool isInitial = false}) async {
    final apiKey = _obterApiKeyAtual();
    final boxUser = Hive.box('box_usuario');

    if (isInitial && apiKey.isNotEmpty) {
      _timerAvisoServidor?.cancel();
      _timerAvisoServidor = Timer(const Duration(milliseconds: 3000), () {
        if (mounted) {
          _momentoExibicaoCard = DateTime.now();
          setState(() => _isLoadingCredits = true);
        }
      });
    }

    if (apiKey.isEmpty) {
      await ApiService.checkOrRegisterDevice();
      _timerAvisoServidor?.cancel();

      if (mounted) {
        setState(() {
          _creditos = 0;
          _isLoadingCredits = false;
        });

        final bool jaExibiuOnboarding =
        boxUser.get('ja_exibiu_onboarding', defaultValue: false) as bool;
        if (!jaExibiuOnboarding && isInitial) {
          boxUser.put('ja_exibiu_onboarding', true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _exibirGuiaPassoAPasso(primeiraVez: true);
          });
        }
      }
    } else {
      final resultado = await ApiService.checkCredits(apiKey);
      _timerAvisoServidor?.cancel();

      if (_isLoadingCredits && _momentoExibicaoCard != null) {
        final tempoVisivel =
            DateTime.now().difference(_momentoExibicaoCard!).inMilliseconds;
        if (tempoVisivel < 1500) {
          await Future.delayed(Duration(milliseconds: 1500 - tempoVisivel));
        }
      }

      if (mounted) {
        setState(() {
          if (resultado['success'] == true) {
            _creditos = resultado['creditos'] ?? 0;
            boxUser.put('cached_creditos', _creditos);
          } else {
            _creditos =
            boxUser.get('cached_creditos', defaultValue: _creditos) as int;
          }
          _isLoadingCredits = false;
          _momentoExibicaoCard = null;
        });
      }
    }
  }

  // Carrossel interativo de Boas-Vindas e Guia ("Próximo" -> "Próximo" -> "Criar Perfil")
  void _exibirGuiaPassoAPasso({bool primeiraVez = false}) {
    final PageController pageController = PageController();
    int paginaAtual = 0;
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    showDialog(
      context: context,
      barrierDismissible: !primeiraVez,
      builder: (ctx) => StatefulBuilder(
        builder: (modalContext, setModalState) {
          final bool ehUltimaPagina = paginaAtual == _etapasGuia.length - 1;

          return AlertDialog(
            backgroundColor: Colors.white,
            insetPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
            shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
            contentPadding: const EdgeInsets.fromLTRB(22, 20, 22, 12),
            content: SizedBox(
              width: double.maxFinite,
              height: 410,
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Passo ${paginaAtual + 1} de ${_etapasGuia.length}',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: Colors.black45,
                        ),
                      ),
                      if (!ehUltimaPagina)
                        TextButton(
                          style: TextButton.styleFrom(
                            padding: EdgeInsets.zero,
                            minimumSize: const Size(40, 24),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () {
                            pageController.animateToPage(
                              _etapasGuia.length - 1,
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeInOut,
                            );
                          },
                          child: const Text(
                            'Pular',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF5C6BC0),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: PageView.builder(
                      controller: pageController,
                      itemCount: _etapasGuia.length,
                      onPageChanged: (index) {
                        setModalState(() => paginaAtual = index);
                      },
                      itemBuilder: (context, index) {
                        final item = _etapasGuia[index];
                        final Color corDestaque = item['cor'] as Color;
                        return Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                color: corDestaque.withOpacity(0.12),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                item['icone'] as IconData,
                                color: corDestaque,
                                size: 42,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              item['titulo'] as String,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 19.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.black87,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              item['destaque'] as String,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.bold,
                                color: corDestaque,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              item['texto'] as String,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 14,
                                color: Colors.black87,
                                height: 1.45,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: List.generate(_etapasGuia.length, (index) {
                      final bool ativo = index == paginaAtual;
                      return AnimatedContainer(
                        duration: const Duration(milliseconds: 220),
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: ativo ? 20 : 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: ativo
                              ? const Color(0xFF5C6BC0)
                              : Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(10),
                        ),
                      );
                    }),
                  ),
                ],
              ),
            ),
            actionsPadding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
            actions: [
              if (!ehUltimaPagina)
                Row(
                  children: [
                    if (paginaAtual > 0)
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.black54,
                            side: BorderSide(color: Colors.grey.shade300),
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12)),
                          ),
                          onPressed: () {
                            pageController.previousPage(
                              duration: const Duration(milliseconds: 280),
                              curve: Curves.easeInOut,
                            );
                          },
                          child: const Text('Anterior'),
                        ),
                      ),
                    if (paginaAtual > 0) const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF5C6BC0),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                        onPressed: () {
                          pageController.nextPage(
                            duration: const Duration(milliseconds: 280),
                            curve: Curves.easeInOut,
                          );
                        },
                        icon: const Icon(Icons.arrow_forward, size: 18),
                        label: const Text(
                          'Próximo',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 15),
                        ),
                      ),
                    ),
                  ],
                )
              else
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!estaLogado) ...[
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.teal.shade600,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                        onPressed: () async {
                          Navigator.pop(ctx);
                          await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                              const PlansScreen(abrirCadastroDireto: true),
                            ),
                          );
                          _inicializarECarregarCreditos();
                        },
                        icon: const Icon(Icons.person_add_alt_1, size: 18),
                        label: const Text(
                          'Criar Perfil e Liberar 1 Crédito',
                          style: TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 14),
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF3949AB),
                        side: const BorderSide(color: Color(0xFF5C6BC0)),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(
                        estaLogado ? 'Concluir' : 'Ir para a Tela Inicial',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 14.5),
                      ),
                    ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }

  // Menu de Escolha Inteligente: Separa Login, Cadastro e Loja
  void _mostrarMenuAcessoOuLoja() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    if (estaLogado) {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (context) => const PlansScreen()),
      ).then((_) => _inicializarECarregarCreditos());
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Acesso do Dentista / Cadastro',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            const Text(
              'Crie seu perfil, confirme o código no seu e-mail e ganhe 1 crédito gratuito para seu teste inicial!',
              style: TextStyle(fontSize: 13, color: Colors.black54),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),

            // Opção 1: Criar Nova Conta
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.teal.shade600,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.person_add_alt_1),
              label: const Text(
                'Criar Conta (Liberar 1 Simulação)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirCadastroDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              },
            ),
            const SizedBox(height: 12),

            // Opção 2: Fazer Login
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF5C6BC0),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.login),
              label: const Text(
                'Já tenho conta / Fazer Login',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirLoginDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              },
            ),
            const SizedBox(height: 12),

            // Opção 3: Ver Pacotes
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF5C6BC0),
                side: const BorderSide(color: Color(0xFF5C6BC0), width: 1.5),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.shopping_cart_outlined),
              label: const Text(
                'Ver Pacotes de Créditos',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (context) => const PlansScreen()),
                );
                _inicializarECarregarCreditos();
              },
            ),
          ],
        ),
      ),
    );
  }

  // Modal inteligente: diferencia visitante sem cadastro de dentista logado com saldo zerado
  void _mostrarAlertaCreditosEsgotados() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(
              estaLogado
                  ? Icons.warning_amber_rounded
                  : Icons.lock_person_outlined,
              color: estaLogado ? Colors.redAccent : const Color(0xFF5C6BC0),
              size: 28,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                estaLogado ? 'Créditos Esgotados' : 'Libere sua 1 Simulação',
                style:
                const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        content: Text(
          estaLogado
              ? 'Você utilizou todas as suas simulações. Adquira um novo pacote na loja para continuar!'
              : 'Sua 1 simulação gratuita está reservada! Crie seu perfil e confirme o código de 6 dígitos enviado para o seu e-mail para liberar seu teste inicial.',
          style: const TextStyle(fontSize: 14, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancelar', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF5C6BC0),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () async {
              Navigator.pop(context);
              if (!estaLogado) {
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirCadastroDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              } else {
                _mostrarMenuAcessoOuLoja();
              }
            },
            icon: Icon(
                estaLogado ? Icons.shopping_cart : Icons.person_add_alt_1,
                size: 18),
            label: Text(
              estaLogado ? 'Adquirir Créditos' : 'Criar Conta Grátis',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  void _mostrarAvisoUltimoCredito() {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Row(
          children: [
            Icon(Icons.info_outline, color: Colors.amber, size: 20),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Atenção: Esta é a sua última simulação disponível!',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
            ),
          ],
        ),
        backgroundColor: Colors.red.shade800,
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  void _aoClicarNovaSimulacao() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    if (!estaLogado || _creditos <= 0) {
      _mostrarAlertaCreditosEsgotados();
      return;
    }

    if (_creditos == 1) {
      _mostrarAvisoUltimoCredito();
    }

    Navigator.pushNamed(context, '/capture')
        .then((_) => _inicializarECarregarCreditos());
  }

  @override
  Widget build(BuildContext context) {
    final apiKeyAtual = _obterApiKeyAtual();
    final bool estaLogado = apiKeyAtual.isNotEmpty;
    final bool saldoZerado = _creditos <= 0;

    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Foto de antes e depois com realce de 70% no fundo
          Opacity(
            opacity: 0.70,
            child: Image.asset(
              'assets/images/antes_depois.jpg',
              fit: BoxFit.cover,
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                // Topo: Guia à esquerda e Créditos à direita
                Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 20.0, vertical: 14.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      // Canto esquerdo: Guia Rápido
                      InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: () => _exibirGuiaPassoAPasso(primeiraVez: false),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 7),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.92),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: const Color(0xFF5C6BC0).withOpacity(0.45),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.06),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.help_outline,
                                  color: Color(0xFF3949AB), size: 17),
                              SizedBox(width: 6),
                              Text(
                                'Guia',
                                style: TextStyle(
                                  color: Color(0xFF3949AB),
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      // Canto direito: Apenas quantidade de Créditos
                      InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: _mostrarMenuAcessoOuLoja,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 7),
                          decoration: BoxDecoration(
                            color: !estaLogado
                                ? Colors.white.withOpacity(0.92)
                                : (saldoZerado
                                ? Colors.red.shade50.withOpacity(0.95)
                                : Colors.white.withOpacity(0.92)),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: !estaLogado
                                  ? Colors.grey.shade400
                                  : (saldoZerado
                                  ? Colors.red.shade400
                                  : const Color(0xFF5C6BC0)
                                  .withOpacity(0.5)),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.06),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                !estaLogado
                                    ? Icons.lock_outline
                                    : (saldoZerado
                                    ? Icons.add_shopping_cart
                                    : Icons.stars),
                                color: !estaLogado
                                    ? Colors.black54
                                    : (saldoZerado
                                    ? Colors.red.shade700
                                    : Colors.amber.shade700),
                                size: 17,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                !estaLogado ? '1 CR' : '$_creditos CR',
                                style: TextStyle(
                                  color: !estaLogado
                                      ? Colors.black87
                                      : (saldoZerado
                                      ? Colors.red.shade800
                                      : const Color(0xFF3949AB)),
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // Título "Dental Smile" centralizado no terço superior, logo abaixo da barra superior
                Padding(
                  padding: const EdgeInsets.only(top: 14.0, bottom: 6.0),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 24, vertical: 10),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.92),
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.06),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: const Text(
                      'Dental Smile',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFF3949AB),
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                ),

                // Conteúdo Central com os 4 botões principais
                Expanded(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 60),
                              textStyle: const TextStyle(
                                  fontSize: 21, fontWeight: FontWeight.w700),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                              backgroundColor: const Color(0xFF5C6BC0),
                              foregroundColor: Colors.white,
                              elevation: 2.5,
                            ),
                            onPressed: _aoClicarNovaSimulacao,
                            icon: const Icon(Icons.camera_alt_outlined,
                                size: 24),
                            label: const Text('Nova Simulação'),
                          ),
                          const SizedBox(height: 16),
                          _buildButton(
                            context,
                            'Histórico de Simulações',
                            '/history',
                            icon: Icons.history,
                          ),
                          const SizedBox(height: 16),
                          _buildButton(
                            context,
                            'Sobre o Tratamento',
                            '/about',
                            icon: Icons.medical_information_outlined,
                          ),
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 56),
                              backgroundColor: Colors.white.withOpacity(0.92),
                              foregroundColor: const Color(0xFF3949AB),
                              side: const BorderSide(
                                  color: Color(0xFF5C6BC0), width: 1.6),
                              textStyle: const TextStyle(
                                  fontSize: 18, fontWeight: FontWeight.w700),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                            onPressed: _mostrarMenuAcessoOuLoja,
                            icon: const Icon(Icons.person_outline, size: 22),
                            label: Text(
                              estaLogado
                                  ? 'Meu Perfil e Créditos'
                                  : 'Perfil / Entrar ou Cadastrar',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Rodapé institucional
                Padding(
                  padding: const EdgeInsets.only(bottom: 14.0, top: 4.0),
                  child: Container(
                    padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.9),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: const Text(
                      'Dental Smile © 2026',
                      style: TextStyle(
                        color: Colors.black54,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isLoadingCredits)
            Container(
              color: Colors.black.withOpacity(0.65),
              child: Center(
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 28),
                  padding:
                  const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B2B2B).withOpacity(0.95),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                        color: Colors.redAccent.withOpacity(0.4), width: 1.2),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(
                        color: Colors.amber,
                        strokeWidth: 3.5,
                      ),
                      const SizedBox(height: 20),
                      const Text(
                        'Estabelecendo conexão com o servidor,',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 6),
                      FadeTransition(
                        opacity: _blinkAnimation,
                        child: const Text(
                          'favor aguardar alguns instantes',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.redAccent,
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            height: 1.3,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildButton(BuildContext context, String label, String route,
      {required IconData icon}) {
    return ElevatedButton.icon(
      style: ElevatedButton.styleFrom(
        minimumSize: const Size(double.infinity, 58),
        textStyle: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        backgroundColor: Colors.indigo[400],
        foregroundColor: Colors.white,
        elevation: 2,
      ),
      onPressed: () => Navigator.pushNamed(context, route),
      icon: Icon(icon, size: 22),
      label: Text(label),
    );
  }
}