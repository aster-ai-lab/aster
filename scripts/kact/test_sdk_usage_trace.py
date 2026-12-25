import json
import unittest

import kimi
import sdk_usage_trace as trace


class UsageTrace(unittest.TestCase):
    def test_unmodified_meter_and_no_content(self):
        packet = dict(usage=dict(prompt_tokens=7,completion_tokens=2,
                                prompt_tokens_details=dict(cached_tokens=0,private_cache_key="private"),
                                arbitrary="private"),choices=[])
        reference,observed = {},{}
        original = kimi.observe
        original(packet,reference)
        with trace.trace():
            kimi.observe(packet,observed)
        self.assertIs(original,kimi.observe)
        frames = observed.pop("usage_frames")
        self.assertNotIn("private",json.dumps(frames))
        self.assertEqual(reference,observed)
        self.assertEqual(trace.classify(observed,frames),"reported_zero")

    def test_missing_is_not_zero(self):
        for fields,status in [
            ({},"no_cache_counter"),
            (dict(prompt_tokens_details=None),"null_or_invalid"),
            (dict(prompt_tokens_details={"cached_tokens":False}),"null_or_invalid"),
            (dict(prompt_cache_miss_tokens=10),"other_cache_field"),
            (dict(input_tokens_details=dict(cached_tokens=2)),"unparsed_hit"),
            (dict(cached_tokens=9,prompt_cache_hit_tokens=7),"conflicting_hit"),
        ]:
            frame = trace.shape(dict(prompt_tokens=10,**fields))
            self.assertEqual(trace.classify(dict(input_tokens=10),[frame]),status)

    def test_trial_binding_and_transcript_validation(self):
        request = dict(request_sha256="a"*64,response_sha256="b"*64,input_tokens=10,cached_tokens=3)
        rows = [dict(arm="A",case="context",repeat=0,requests=[request])]
        entry = dict(arm="A",case="context",repeat=0,index=0,request="a"*64,response="b"*64,
                     frames=[trace.shape(dict(prompt_tokens=10,cached_tokens=3))])
        self.assertEqual(trace.summarize(rows,[entry])["arms"]["A"],{"reported_positive":1})
        for altered in [dict(entry,index=1),dict(entry,response="a"*64),dict(entry,frames=[dict(other_cache_fields=0,unexpected=0)]),
                        dict(entry,frames=[trace.shape(dict(prompt_tokens=11,cached_tokens=3))]),
                        dict(entry,frames=[trace.shape(dict(prompt_tokens=10,cached_tokens=4))])]:
            with self.assertRaises(ValueError):
                trace.summarize(rows,[altered])


if __name__=="__main__":
    unittest.main()
