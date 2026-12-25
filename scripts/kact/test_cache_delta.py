import unittest

import cache_delta_live as delta
import cache_delta_audit as audit
import kimi


class CacheDelta(unittest.TestCase):
    def test_boundaries_preserve_totals_and_text(self):
        for hit in (None,0,37):
            for mode in delta.MODES:
                usage = dict(prompt_tokens=83,completion_tokens=5)
                if hit is not None:
                    usage["prompt_tokens_details"] = dict(cached_tokens=hit)
                frames = list(delta.events(mode,"anthropic",["cedar"],[],usage))
                first = frames[0]["message"]["usage"]
                end = frames[-2]["usage"]
                self.assertEqual(first["input_tokens"],0 if mode=="late" else 83-(hit or 0))
                self.assertEqual("cache_read_input_tokens" in first,hit is not None and mode=="start")
                merged = first|end
                self.assertEqual(merged.get("cache_read_input_tokens"),hit)
                self.assertEqual(merged["input_tokens"]+(hit or 0),83)
                self.assertEqual(merged["output_tokens"],5)
                self.assertEqual(frames[2]["delta"]["text"],"cedar")

    def test_delivery_rejects_substitution_or_missing_tool_result(self):
        row = dict(answer=kimi.digest(b"cedar"),requests=[],frames=[])
        task = dict(acceptable=["cedar"],files=["parcel"])
        for i in range(2):
            row["requests"].append(dict(stream=True,request_sha256=str(i)*64,response_sha256="b"*64,
                                    sent_finish=True,finish="tool_calls" if not i else "stop"))
            row["frames"].append(dict(protocol="anthropic",upstream_sha256=str(i)*64,
                                    model_reply_sha256="b"*64,native_sha256="c"*64,
                                    native_reply_sha256="d"*64,results=i,calls=1-i))
        audit.verify_delivery(row,task)
        for field,value in (("results",0),("upstream_sha256","e"*64)):
            with self.assertRaises(ValueError):
                audit.verify_delivery(row|dict(frames=[row["frames"][0],row["frames"][1]|{field:value}]),task)
        with self.assertRaises(ValueError):
            audit.verify_delivery(row|dict(answer=kimi.digest(b"wrong")),task)


if __name__=="__main__":
    unittest.main()
