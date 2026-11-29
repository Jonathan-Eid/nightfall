#include "swipe_decoder/beam_search.hpp"
#include <fstream>
#include <cstring>
#include <string>
using namespace swipe_decoder;
static Trie trie;
static TrieBeamSearch beam(100, ScoringParams{0.4056f,0.0176f,0.9866f,0.f,0.4234f,1.0382f}, 26);
extern "C" size_t init(const char* file) {
  std::ifstream in(file); std::string line,w; float f;
  while(std::getline(in,line)) {
    if(line.empty() || line[0]=='#') continue;
    auto p=line.find(' '); if(p==std::string::npos) return 0;
    trie.insert(line.substr(0,p),std::stof(line.substr(p+1)));
  }
  return trie.size();
}
extern "C" int rank_words(const float* lp, char* out) {
  std::vector<DecodedWord> result;
  beam.decode_with_scores(trie.itrie(),result,lp,32,1.f,100);
  beam.finish_decode(result,3);
  std::string s;
  for(const auto& w : result) { if(!s.empty()) s+='\t'; s+=w.word; }
  if(s.size()>=256) return -1;
  std::strcpy(out,s.c_str());
  return int(result.size());
}
