import 'dart:convert';
import 'dart:js_interop';

import 'fuzzy_search.dart';

@JS('natluPhoneticSearch')
external JSPromise<JSString> _search(JSString query, JSString reference, JSNumber maxDist);

Future<List<FuzzyMatch>> searchInWebWorker(String query, String reference, int maxDist) async {
  final json = (await _search(query.toJS, reference.toJS, maxDist.toJS).toDart).toDart;
  final matches = jsonDecode(json) as List<dynamic>;
  return matches.map((item) => FuzzyMatch(
    start: item['start'] as int,
    end: item['end'] as int,
    dist: item['dist'] as int,
  )).toList();
}
